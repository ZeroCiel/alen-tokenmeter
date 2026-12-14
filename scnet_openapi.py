# -*- coding: utf-8 -*-
"""scnet_openapi.py -- SCNet AK/SK -> region tokens, then /center probe.

Credentials: tokens/scnet-aksk.txt (user / accessKey / secretKey), gitignored.
Never prints the SK or full tokens.

usage:
  py -3 scnet_openapi.py          # sign, get tokens, probe /center
  py -3 scnet_openapi.py --dry    # only show what would be sent (masked)
"""
import argparse
import hashlib
import hmac
import io
import json
import os
import sys
import time
import urllib.error
import urllib.request

TOKEN_FILE = r"D:\Backup\Documents\deepseek-harness\default-workspace\tokens\scnet-aksk.txt"
TOKENS_URL = "https://api.scnet.cn/api/user/v3/tokens"
CENTER_URL = "https://www.scnet.cn/ac/openapi/v2/center"   # docs: center lives on www.scnet.cn, not api.scnet.cn
USER_URL = "https://www.scnet.cn/ac/openapi/v2/user"      # platform-level probe (clusterId=0 token works here)


def load_creds():
    d = {}
    for line in open(TOKEN_FILE, encoding="utf-8-sig"):
        line = line.strip()
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            d[k.strip()] = v.strip()
    missing = [k for k in ("user", "accessKey", "secretKey") if not d.get(k)]
    if missing:
        raise ValueError("missing credential fields: " + ", ".join(missing))
    return d


def sign(ak, sk, user, timestamp):
    msg = '{"accessKey":"%s","timestamp":"%s","user":"%s"}' % (ak, timestamp, user)
    return hmac.new(sk.encode("utf-8"), msg.encode("utf-8"), hashlib.sha256).hexdigest().lower()


def post(url, headers, timeout=40):
    req = urllib.request.Request(url, data=b"{}", headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.status, r.read().decode("utf-8", "replace")


def get(url, headers, timeout=40):
    req = urllib.request.Request(url, headers=headers, method="GET")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.status, r.read().decode("utf-8", "replace")


def short(s, n=8):
    s = str(s)
    return s[:4] + "..." + s[-4:] + "(len=%d)" % len(s) if len(s) > n else s


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry", action="store_true")
    args = ap.parse_args()
    c = load_creds()
    ts = str(int(time.time()))
    sig = sign(c["accessKey"], c["secretKey"], c["user"], ts)
    print("user=%s accessKey=%s timestamp=%s signature=%s"
          % (c["user"], short(c["accessKey"]), ts, short(sig)))
    if args.dry:
        print("DRY RUN - no request sent")
        return 0

    try:
        status, body = post(TOKENS_URL, {
            "user": c["user"],
            "accessKey": c["accessKey"],
            "timestamp": ts,
            "signature": sig,
            "Content-Type": "application/json",
        })
    except urllib.error.HTTPError as e:
        print("tokens HTTP %s %s" % (e.code, e.read().decode("utf-8", "replace")[:300]))
        return 2
    except Exception as e:
        print("tokens ERR %r" % (e,))
        return 2

    try:
        d = json.loads(body)
    except Exception:
        print("tokens HTTP %s body=%s" % (status, body[:300]))
        return 2
    code = str(d.get("code"))
    print("tokens HTTP=%s code=%s msg=%s regions=%d"
          % (status, code, d.get("msg"), len(d.get("data") or [])))
    if code != "0":
        return 3

    regions = []
    for r in d.get("data") or []:
        tok = r.get("token")
        regions.append(r)
        print("  region clusterId=%s name=%s token=%s"
              % (r.get("clusterId"), r.get("clusterName"), short(tok) if tok else "NULL"))
    platform = next((r for r in regions if str(r.get("clusterId")) in ("0", "ac")), None)
    if not platform or not platform.get("token"):
        print("no platform token -> skip platform probes")
        return 4

    # A platform token only proves AK/SK signing works. Compute regions are what
    # job/file/container APIs need; without one, HPC OpenAPI is not usable yet.
    try:
        st, bd = get(USER_URL, {"token": platform["token"],
                                "Content-Type": "application/json"})
        print("platform /user HTTP=%s body=%s" % (st, bd[:400]))
    except Exception as e:
        print("platform /user ERR %r" % (e,))

    compute = [r for r in regions if str(r.get("clusterId")) not in ("0", "ac")
               and r.get("token")]
    if not compute:
        print("NO compute-region token: account has no authorized HPC region; "
              "job/file/container APIs unavailable (need region resource/activation)")
        return 5

    try:
        st2, bd2 = get(CENTER_URL, {"token": compute[0]["token"],
                                    "Content-Type": "application/json"})
        print("center HTTP=%s body=%s" % (st2, bd2[:1200]))
    except urllib.error.HTTPError as e:
        print("center HTTP %s %s" % (e.code, e.read().decode("utf-8", "replace")[:300]))
    except Exception as e:
        print("center ERR %r" % (e,))
    return 0


if __name__ == "__main__":
    sys.exit(main())
