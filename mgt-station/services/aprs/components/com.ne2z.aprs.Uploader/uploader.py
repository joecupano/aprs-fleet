#!/usr/bin/env python3
"""Upload Direwolf daily CSV logs to S3. Credentials come from Greengrass TES."""
import argparse, json, logging, os, pathlib, time
import boto3
from botocore.exceptions import BotoCoreError, ClientError

ap = argparse.ArgumentParser()
ap.add_argument("--bucket", required=True)
ap.add_argument("--prefix", default="aprs")
ap.add_argument("--logdir", default="/var/lib/iot-services/aprs/logs")
ap.add_argument("--interval", type=int, default=300)
ap.add_argument("--retention-days", type=float, default=7)
ap.add_argument("--state", required=True)
args = ap.parse_args()

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("aprs-uploader")
# Greengrass sets AWS_IOT_THING_NAME. The device role only allows writes under
# <prefix>/thing=<this thing>/, so never guess the name from the hostname.
thing = os.environ.get("AWS_IOT_THING_NAME", "")
if not thing:
    log.error("AWS_IOT_THING_NAME is not set; refusing to upload under a guessed prefix")
    raise SystemExit(1)
s3 = boto3.client("s3")
logdir = pathlib.Path(args.logdir)
state_path = pathlib.Path(args.state)
state = json.loads(state_path.read_text()) if state_path.exists() else {}


def save_state():
    tmp = state_path.with_suffix(".tmp")
    tmp.write_text(json.dumps(state))
    tmp.replace(state_path)


def upload(f: pathlib.Path) -> str:
    day = f.stem  # Direwolf names daily logs YYYY-MM-DD.log
    key = f"{args.prefix}/thing={thing}/dt={day}/{thing}_{day}.csv"
    s3.upload_file(str(f), args.bucket, key,
                   ExtraArgs={"ContentType": "text/csv", "Metadata": {"thing": thing}})
    return key


log.info("Uploader start: thing=%s bucket=%s logdir=%s", thing, args.bucket, logdir)
while True:
    for f in sorted(logdir.glob("*.log")):
        st = f.stat()
        sig = f"{st.st_size}:{int(st.st_mtime)}"
        if state.get(f.name) != sig:
            try:
                key = upload(f)
                state[f.name] = sig
                log.info("uploaded %s -> s3://%s/%s (%d bytes)", f.name, args.bucket, key, st.st_size)
            except (BotoCoreError, ClientError) as e:
                log.warning("upload failed for %s: %s (will retry)", f.name, e)
                continue
        # Prune local files only once their final state is safely in S3
        if (time.time() - st.st_mtime) / 86400 > args.retention_days and state.get(f.name) == sig:
            f.unlink()
            state.pop(f.name, None)
            log.info("pruned %s", f.name)
    save_state()
    time.sleep(args.interval)
