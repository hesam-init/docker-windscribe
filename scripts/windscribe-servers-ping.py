#!/usr/bin/env python3
"""List Windscribe VPN servers alongside live host-side ICMP ping latency."""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time

TRAILING_TAG_RE = re.compile(r"(?:\s+\((?:Pro|Disabled|10 Gbps)\))+\s*$")
IPV4_RE = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b")
PINNED_IP_RE = re.compile(r"\s*\[((?:\d{1,3}\.){3}\d{1,3})\]\s*")
SUMMARY_RTT_RE = re.compile(r"(?:min/avg/max/(?:mdev|stddev))\s*=\s*[0-9.]+/([0-9.]+)/")
SAMPLE_RTT_RE = re.compile(r"time[=<]\s*([0-9.]+)\s*ms")


def positive_int(value):
    """Argparse type validator for integers >= 1."""
    try:
        ival = int(value)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"invalid integer value: {value!r}") from exc
    if ival < 1:
        raise argparse.ArgumentTypeError(f"value must be >= 1, got {ival}")
    return ival


def parse_pro_mode(value):
    """Normalize PRO filter flag to 'all', 'only', or 'no'."""
    norm = value.strip().lower()
    if norm in ("", "all"):
        return "all"
    if norm in ("yes", "true", "1", "on", "only"):
        return "only"
    if norm in ("no", "false", "0", "off", "free", "none"):
        return "no"
    raise argparse.ArgumentTypeError(f"invalid PRO value {value!r} (expected true|false|all)")


def decode_qsettings_value(raw):
    """Decode a QSettings INI string value into a Python string."""
    raw = raw.strip()
    if raw.startswith('"') and raw.endswith('"'):
        try:
            return json.loads(raw)
        except json.JSONDecodeError:
            # Fallback for QSettings non-JSON escape sequences
            inner = raw[1:-1]
            return bytes(inner, "utf-8").decode("unicode_escape")
    return raw


def parse_json_field(obj, key, required=False, default=None):
    """Parse a string-or-dict JSON field from wsnetSettings."""
    val = obj.get(key)
    if val is None or val == "":
        if required:
            raise ValueError(f"Missing required field '{key}' in wsnetSettings")
        return default
    if isinstance(val, str):
        return json.loads(val)
    return val


def build_targets(dc, servers_by_dc, disabled):
    """Build ordered, deduplicated ping targets (IP first, then hostnames)."""
    candidates = []
    dc_ips = servers_by_dc.get(dc.get("id"), [])
    if dc_ips:
        candidates.append(dc_ips[0])
    if dc.get("wg_endpoint"):
        candidates.append(dc["wg_endpoint"])
    if dc.get("ovpn_x509"):
        candidates.append(dc["ovpn_x509"])

    seen = set()
    unique = []
    for cand in candidates:
        if cand and cand not in seen:
            seen.add(cand)
            unique.append(cand)

    max_targets = 1 if disabled else 2
    return unique[:max_targets]


def load_inventory(conf_path):
    """Load Windscribe datacenter and server inventory from Windscribe2.conf."""
    if not os.path.isfile(conf_path):
        raise FileNotFoundError(
            f"Windscribe server inventory not found in {conf_path}. "
            "Run 'make up' and 'make login' first."
        )

    wsnet_raw = None
    with open(conf_path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            if line.startswith("wsnetSettings="):
                wsnet_raw = line.split("=", 1)[1].rstrip("\r\n")
                break

    if not wsnet_raw:
        raise ValueError(
            f"wsnetSettings not found in {conf_path}. "
            "Ensure Windscribe has logged in and synced server inventory."
        )

    wsnet_obj = json.loads(decode_qsettings_value(wsnet_raw))
    inv_locations = parse_json_field(wsnet_obj, "invLocations", required=True)
    inv_servers = parse_json_field(wsnet_obj, "invServers", default={"servers": []})
    session_status = parse_json_field(wsnet_obj, "sessionStatus", default={})

    # Discard sensitive session fields immediately; only keep entitlement metadata
    ss_data = (session_status or {}).get("data") or {}
    is_premium = bool(ss_data.get("is_premium"))
    alc = set(ss_data.get("alc") or [])
    wsnet_obj.clear()

    servers_by_dc = {}
    for srv in (inv_servers or {}).get("servers") or []:
        dc_id = srv.get("dc_id")
        ip = srv.get("ip")
        if dc_id is not None and ip:
            servers_by_dc.setdefault(dc_id, []).append(ip)

    ordered_entries = []
    dc_by_full_name = {}
    dc_by_city_nick = {}

    locations = (inv_locations.get("data") or {}).get("locations") or []
    for loc in locations:
        region = loc.get("name", "")
        short_name = loc.get("short_name", "")
        country_code = loc.get("country_code", "")

        for dc in loc.get("datacenters") or []:
            city = dc.get("city", "")
            nick = dc.get("nick", "")
            unlocked = (
                is_premium
                or dc.get("premium", 1) == 0
                or short_name in alc
                or country_code in alc
            )
            disabled = dc.get("status", 1) != 1

            label = f"{region} - {city} - {nick}"
            if not unlocked:
                label += " (Pro)"
            elif disabled:
                label += " (Disabled)"
            if dc.get("link_speed", 0) >= 10000:
                label += " (10 Gbps)"

            targets = build_targets(dc, servers_by_dc, disabled)
            entry = {
                "label": label,
                "unlocked": unlocked,
                "disabled": disabled,
                "targets": targets,
            }
            ordered_entries.append(entry)
            dc_by_full_name[f"{region} - {city} - {nick}"] = entry
            city_nick_key = f"{city} - {nick}"
            if city_nick_key not in dc_by_city_nick:
                dc_by_city_nick[city_nick_key] = entry

    return {
        "entries": ordered_entries,
        "by_full_name": dc_by_full_name,
        "by_city_nick": dc_by_city_nick,
    }


def query_ws_cli_locations(compose_cmd, service, loc_type):
    """Run `windscribe-exec locations` inside the running container if available."""
    if not compose_cmd:
        return None
    cmd = shlex.split(compose_cmd) + [
        "exec",
        "-T",
        service,
        "/usr/local/bin/windscribe-exec",
        "locations",
    ]
    if loc_type:
        cmd.append(loc_type)
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None

    if proc.returncode != 0:
        return None
    lines = [line.strip() for line in proc.stdout.splitlines() if line.strip()]
    return lines


def strip_location_tags(line):
    """Remove trailing `(Pro)`, `(Disabled)`, `(10 Gbps)` tags from a location line."""
    return TRAILING_TAG_RE.sub("", line).strip()


def resolve_server_list(inventory, compose_cmd, service, loc_type):
    """Resolve the ordered list of server entries to ping and any best-location alias."""
    ws_lines = query_ws_cli_locations(compose_cmd, service, loc_type)
    best_location = None

    if loc_type in ("fav", "static"):
        if ws_lines is None:
            raise RuntimeError(
                f"Cannot list TYPE={loc_type} servers: container '{service}' is not running or windscribe-exec failed. "
                "Start the container with 'make up' first."
            )
        entries = []
        for line in ws_lines:
            if loc_type == "static":
                ip_match = IPV4_RE.search(line)
                targets = [ip_match.group(0)] if ip_match else []
                entries.append(
                    {
                        "label": line,
                        "unlocked": True,
                        "disabled": "(Disabled)" in line,
                        "targets": targets,
                    }
                )
            else:
                pinned_match = PINNED_IP_RE.search(line)
                pinned_ip = pinned_match.group(1) if pinned_match else None
                base = strip_location_tags(line)
                if pinned_match:
                    base = PINNED_IP_RE.sub(" ", base).strip()
                matched = inventory["by_city_nick"].get(base)
                targets = []
                if pinned_ip:
                    targets.append(pinned_ip)
                if matched:
                    for tgt in matched["targets"]:
                        if tgt not in targets:
                            targets.append(tgt)
                entries.append(
                    {
                        "label": line,
                        "unlocked": matched["unlocked"] if matched else ("(Pro)" not in line),
                        "disabled": matched["disabled"] if matched else ("(Disabled)" in line),
                        "targets": targets[:2],
                    }
                )
        return entries, best_location

    if ws_lines is not None:
        entries = []
        for line in ws_lines:
            if line.startswith("Best Location - "):
                best_location = strip_location_tags(line.split(" - ", 1)[1])
                continue
            base = strip_location_tags(line)
            matched = inventory["by_full_name"].get(base)
            if matched:
                entries.append(
                    {
                        "label": line,
                        "unlocked": matched["unlocked"],
                        "disabled": matched["disabled"],
                        "targets": matched["targets"],
                    }
                )
            else:
                entries.append(
                    {
                        "label": line,
                        "unlocked": "(Pro)" not in line,
                        "disabled": "(Disabled)" in line,
                        "targets": [],
                    }
                )
        if entries:
            return entries, best_location

    # Graceful fallback to Windscribe2.conf inventory when container is stopped
    return list(inventory["entries"]), best_location


def filter_entries(entries, available_only, pro_mode, filter_pattern):
    """Filter server entries by availability, Pro tag, and optional regex/substring pattern."""
    result = entries
    if available_only:
        result = [
            e
            for e in result
            if e["unlocked"]
            and not e["disabled"]
            and "(Pro)" not in e["label"]
            and "(Disabled)" not in e["label"]
        ]

    if pro_mode == "only":
        result = [e for e in result if "(Pro)" in e["label"]]
    elif pro_mode == "no":
        result = [e for e in result if "(Pro)" not in e["label"]]

    if filter_pattern:
        try:
            pattern = re.compile(filter_pattern, re.IGNORECASE)
        except re.error:
            pattern = re.compile(re.escape(filter_pattern), re.IGNORECASE)
        result = [e for e in result if pattern.search(e["label"])]

    return result


def parse_ping_rtt(stdout):
    """Extract average RTT in milliseconds from ping output, or None."""
    summary_match = SUMMARY_RTT_RE.search(stdout)
    if summary_match:
        return float(summary_match.group(1))

    samples = [float(val) for val in SAMPLE_RTT_RE.findall(stdout)]
    if samples:
        return sum(samples) / len(samples)
    return None


def build_ping_cmd(ping_bin, target, count, timeout, use_fast_interval):
    """Construct OS-appropriate ping command."""
    deadline = timeout + (1 if count > 1 else 0)
    if sys.platform == "darwin":
        cmd = [ping_bin, "-n", "-c", str(count), "-W", str(timeout * 1000), "-t", str(deadline)]
    else:
        cmd = [ping_bin, "-n", "-c", str(count), "-W", str(timeout), "-w", str(deadline)]

    if use_fast_interval and count > 1:
        cmd.extend(["-i", "0.2"])
    cmd.append(target)
    return cmd, deadline


def ping_host(ping_bin, target, count, timeout):
    """Ping a single host or IP and return average RTT in ms, or None."""
    cmd, deadline = build_ping_cmd(ping_bin, target, count, timeout, use_fast_interval=True)
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=deadline + 2,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None

    # Some environments disallow `-i 0.2` for unprivileged users; retry once without `-i`
    if proc.returncode != 0 and count > 1 and proc.stderr:
        err_lower = proc.stderr.lower()
        if "interval" in err_lower or "flood" in err_lower or "permission" in err_lower:
            cmd, _ = build_ping_cmd(ping_bin, target, count, timeout, use_fast_interval=False)
            try:
                proc = subprocess.run(
                    cmd,
                    capture_output=True,
                    text=True,
                    timeout=count * timeout + 2,
                    check=False,
                )
            except (OSError, subprocess.SubprocessError):
                return None

    return parse_ping_rtt(proc.stdout)


def ping_entry(ping_bin, index, entry, count, timeout):
    """Ping candidate targets for a datacenter in order, stopping on first reply."""
    rtt = None
    for target in entry["targets"]:
        rtt = ping_host(ping_bin, target, count, timeout)
        if rtt is not None:
            break
    return index, entry, rtt


def format_ping_cell(rtt, use_color):
    """Format fixed-width 9-char ping cell, padding before applying ANSI color."""
    if rtt is None:
        text = "   N/A   "
        if use_color:
            return f"\033[2m{text}\033[0m"
        return text

    text = f"{rtt:6.1f} ms"
    if not use_color:
        return text
    if rtt < 100.0:
        color = "\033[32m"
    elif rtt < 200.0:
        color = "\033[33m"
    else:
        color = "\033[31m"
    return f"{color}{text}\033[0m"


def parse_args(argv):
    """Parse CLI arguments."""
    parser = argparse.ArgumentParser(
        description="List Windscribe servers with live host-side ICMP ping latency."
    )
    parser.add_argument(
        "--conf",
        default=os.path.join(".", "data", "windscribe", ".config", "Windscribe", "Windscribe2.conf"),
        help="Path to Windscribe2.conf",
    )
    parser.add_argument(
        "--compose-cmd",
        default="",
        help="Docker Compose base command (optional)",
    )
    parser.add_argument(
        "--service",
        default="windscribe",
        help="Docker Compose service name (default: windscribe)",
    )
    parser.add_argument(
        "--type",
        choices=["", "fav", "static"],
        default="",
        help="Optional server list type (fav or static)",
    )
    parser.add_argument(
        "--filter",
        default="",
        help="Case-insensitive regex/substring filter on server label",
    )
    parser.add_argument(
        "--available",
        action="store_true",
        help="Show only unlocked, non-disabled servers",
    )
    parser.add_argument(
        "--pro",
        type=parse_pro_mode,
        default="all",
        help="Filter by Pro tag: true (Pro only), false (non-Pro only), all (default)",
    )
    parser.add_argument(
        "--sort",
        choices=["ping", "name"],
        default="ping",
        help="Sort order: ping (fastest first, default) or name (original order)",
    )
    parser.add_argument(
        "--count",
        type=positive_int,
        default=2,
        help="ICMP echo count per server (default: 2)",
    )
    parser.add_argument(
        "--timeout",
        type=positive_int,
        default=2,
        help="Per-probe timeout in seconds (default: 2)",
    )
    parser.add_argument(
        "--workers",
        type=positive_int,
        default=50,
        help="Max concurrent ping threads (default: 50)",
    )
    parser.add_argument(
        "--no-color",
        action="store_true",
        help="Disable ANSI color output",
    )
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)

    ping_bin = shutil.which("ping")
    if not ping_bin:
        print("Error: 'ping' command not found on host PATH.", file=sys.stderr)
        return 1

    try:
        inventory = load_inventory(args.conf)
        entries, best_location = resolve_server_list(
            inventory, args.compose_cmd, args.service, args.type
        )
    except (FileNotFoundError, RuntimeError, ValueError, json.JSONDecodeError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    filtered = filter_entries(entries, args.available, args.pro, args.filter)
    if not filtered:
        print("No matching servers found.", file=sys.stderr)
        return 0

    total = len(filtered)
    max_workers = min(args.workers, total)
    show_progress = sys.stderr.isatty()
    start_time = time.monotonic()

    results = []
    completed = 0
    with ThreadPoolExecutor(max_workers=max_workers) as executor:
        futures = [
            executor.submit(ping_entry, ping_bin, idx, entry, args.count, args.timeout)
            for idx, entry in enumerate(filtered)
        ]
        for fut in as_completed(futures):
            results.append(fut.result())
            completed += 1
            if show_progress:
                print(
                    f"\rPinging {completed}/{total} servers...",
                    end="",
                    file=sys.stderr,
                    flush=True,
                )

    if show_progress:
        print("\r\033[K", end="", file=sys.stderr, flush=True)

    elapsed = time.monotonic() - start_time

    if args.sort == "ping":
        results.sort(key=lambda item: (item[2] is None, item[2] if item[2] is not None else float("inf"), item[0]))
    else:
        results.sort(key=lambda item: item[0])

    use_color = (
        not args.no_color
        and sys.stdout.isatty()
        and os.environ.get("NO_COLOR", "") == ""
    )

    print(f"{'PING':<9}  LOCATION")
    print(f"{'-' * 9}  {'-' * 60}")
    for _, entry, rtt in results:
        ping_cell = format_ping_cell(rtt, use_color)
        print(f"{ping_cell}  {entry['label']}")
    sys.stdout.flush()

    ok_count = sum(1 for _, _, rtt in results if rtt is not None)
    fail_count = total - ok_count
    summary = f"Pinged {total} servers ({ok_count} reachable, {fail_count} unreachable) in {elapsed:.1f}s"
    if best_location and not args.filter and not args.type and args.pro != "only":
        summary += f" | Windscribe best: {best_location}"
    print(summary, file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
