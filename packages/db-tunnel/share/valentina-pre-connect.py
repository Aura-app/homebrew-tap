# Valentina pre-connect hook: sets the password to a fresh IAM token.
import os, shutil, subprocess as sp
TUNNEL_NAME = "dev-writer"
e = dict(os.environ)
e["PATH"] = os.pathsep.join([os.path.expanduser("~/.nix-profile/bin"), "/run/current-system/sw/bin", "/opt/homebrew/bin", "/usr/local/bin", "/home/linuxbrew/.linuxbrew/bin", e.get("PATH", "")])
c = e.get("DB_AUTH_TOKEN_COMMAND") or shutil.which("db-auth-token", path=e["PATH"])
if not c:
    raise RuntimeError("db-auth-token not found; install db-tunnel")
a = [c, e.get("DB_TUNNEL_NAME", TUNNEL_NAME)] + (["--db-user", params.user] if params.user else [])
params.password = sp.check_output(a, env=e, text=True).strip()
if not params.password:
    raise RuntimeError("db-auth-token returned an empty token")
