"""Settings of the Mac side. For each one: the environment variable if it is set (even empty), else config.json
next to these scripts, else the default. launcher.c gives export.py a fixed environment, so for scheduled exports
only config.json counts. Whoever can write that file decides where the journal is sent: protect it like the scripts."""
import json, os, re
from pathlib import Path

FILE = Path(__file__).resolve().with_name("config.json")
# key: (environment variable, default)
KEYS = {
    "ssh": ("MNEMO_SSH", ""),                                          # empty: nothing is sent or read over ssh
    "remote_dir": ("MNEMO_REMOTE_DIR", "/var/lib/mnemo-life"),
    "health_path": ("MNEMO_HEALTH_PATH", "/var/lib/bracelet/health.json"),
    "vault": ("MNEMO_VAULT", ""),                                      # empty: source not read
    "zoom": ("MNEMO_ZOOM", "~/Documents/Zoom"),                        # empty: source not read
    "git_authors": ("MNEMO_GIT_AUTHORS", ""),                          # regular expression, in addition to user.email
    "git_skip": ("MNEMO_GIT_SKIP", []),                                # more folder names not searched for repositories
}
# both end up in a command line, locally or on the server: no spaces, no shell characters, no leading dash
_HOST = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.@-]*")
_REMOTE = re.compile(r"[A-Za-z0-9_./][A-Za-z0-9_./-]*")


class Invalid(SystemExit):
    pass


def load(environ=None, path=None):
    environ = os.environ if environ is None else environ
    path = FILE if path is None else Path(path)
    try:
        stored = json.loads(path.read_text())
    except FileNotFoundError:
        stored = {}
    except (OSError, ValueError) as e:
        raise Invalid(f"{path}: cannot be read as JSON ({type(e).__name__})")
    if not isinstance(stored, dict) or set(stored) - set(KEYS):
        raise Invalid(f"{path}: expected an object with these keys only: {', '.join(KEYS)}")
    out = {}
    for key, (variable, default) in KEYS.items():
        value = stored.get(key, default)
        if variable in environ:
            value = environ[variable]
            if key == "git_skip":
                value = [x.strip() for x in value.split(",") if x.strip()]
        good = (isinstance(value, list) and all(isinstance(x, str) for x in value)) if key == "git_skip" else isinstance(value, str)
        if not good:
            raise Invalid(f"setting {key}: wrong type")
        out[key] = value
    if out["ssh"] and not _HOST.fullmatch(out["ssh"]):
        raise Invalid("setting ssh: use a host alias, host or user@host")
    for key in ("remote_dir", "health_path"):
        if not _REMOTE.fullmatch(out[key]):
            raise Invalid(f"setting {key}: letters, digits, _ . / - only")
    return out


def folder(value, home=None):
    """A configured folder as a Path (~ and relative paths start at the home folder), or None if unset."""
    if not value:
        return None
    home = Path(home or Path.home())
    if value == "~" or value.startswith("~/"):
        return home / value[2:]
    return home / value  # an absolute value replaces home
