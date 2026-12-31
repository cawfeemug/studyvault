"""Load test for the scaling and failover tests. Run in AWS CloudShell:

    python3 load_test.py http://LOAD-BALANCER-ADDRESS --users 12 --minutes 20

Each simulated user logs in and opens the file list, again and again. Checking a
bcrypt password uses a lot of CPU, which is what makes the Auto Scaling Group grow.
A summary line is printed every 10 seconds and saved to a CSV file for the report.
"""
import argparse
import csv
import getpass
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from http.cookiejar import CookieJar

lock = threading.Lock()
results = []  # (seconds taken, worked?) since the last summary line


def simulated_user(base, form, end):
    while time.time() < end:
        browser = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(CookieJar()))
        started = time.time()
        try:
            # A correct login redirects to the file list, so this covers both pages.
            with browser.open(base + "/login", data=form, timeout=30) as reply:
                worked = b"Shared files" in reply.read()
        except (urllib.error.URLError, OSError):
            worked = False
            time.sleep(0.5)
        with lock:
            results.append((time.time() - started, worked))


def instance_count():
    """Instances in service, or blank if the AWS command is not available."""
    try:
        return subprocess.run(
            ["aws", "autoscaling", "describe-auto-scaling-groups", "--region", "us-east-1",
             "--auto-scaling-group-names", "studyvault-asg", "--output", "text", "--query",
             "length(AutoScalingGroups[0].Instances[?LifecycleState=='InService'])"],
            capture_output=True, text=True, timeout=9).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("url")
    parser.add_argument("--users", type=int, default=12)
    parser.add_argument("--minutes", type=float, default=20)
    args = parser.parse_args()
    base = args.url.rstrip("/")
    email = input("Test account email: ")
    password = getpass.getpass("Test account password (hidden): ")
    form = urllib.parse.urlencode({"email": email, "password": password}).encode()

    try:
        with urllib.request.build_opener(urllib.request.HTTPCookieProcessor(CookieJar())).open(
                base + "/login", data=form, timeout=30) as reply:
            if b"Shared files" not in reply.read():
                raise SystemExit("The login did not reach the file list. Check the address.")
    except urllib.error.HTTPError as error:
        raise SystemExit(f"Login failed (HTTP {error.code}). Check the email and password.")
    except (urllib.error.URLError, OSError) as error:
        raise SystemExit(f"Could not reach the app: {error}")

    start = time.time()
    end = start + args.minutes * 60
    for _ in range(args.users):
        threading.Thread(target=simulated_user, args=(base, form, end), daemon=True).start()

    name = datetime.now(timezone.utc).strftime("load-test-%Y%m%d-%H%M%S.csv")
    total = failed = 0
    with open(name, "w", newline="") as file:
        writer = csv.writer(file)
        writer.writerow(["time_utc", "logins", "failed", "average_seconds", "slowest_seconds", "instances"])
        print("Press Ctrl+C to stop early.\ntime_utc  logins  failed  average_s  slowest_s  instances")
        try:
            while time.time() < end:
                time.sleep(max(0, min(10, end - time.time())))
                with lock:
                    batch = results[:]
                    results.clear()
                bad = sum(1 for _, worked in batch if not worked)
                times = [taken for taken, _ in batch] or [0]
                row = [datetime.now(timezone.utc).strftime("%H:%M:%S"), len(batch), bad,
                       round(sum(times) / len(times), 2), round(max(times), 2), instance_count()]
                writer.writerow(row)
                file.flush()
                print("{:>8}  {:>6}  {:>6}  {:>9}  {:>9}  {:>9}".format(*row))
                total += len(batch)
                failed += bad
        except KeyboardInterrupt:
            pass
    minutes = (time.time() - start) / 60
    print(f"\n{total} logins in {minutes:.1f} minutes, {failed} failed. Saved to {name}")


if __name__ == "__main__":
    main()
