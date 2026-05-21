# `sshpick` — copy-out bundle

A terminal SSH server picker for a Windows-PowerShell-as-host + WSL2 workflow. This single file contains every source file for the project. To use it, create a fresh repo and drop the files in:

```bash
# in WSL2 (Ubuntu)
mkdir -p ~/code/sshpick && cd ~/code/sshpick
git init -b main
# copy each file below into the paths shown
pipx install -e .
```

Then add the PowerShell launcher (last section) to `$PROFILE` on Windows and you're done.

This file is unrelated to `raspberrypi_scripts` — it lives here only because the planning sandbox is locked to this repo. Delete it once you've extracted it.

---

## Project layout

```
sshpick/
├── pyproject.toml
├── README.md
├── .gitignore
├── src/sshpick/
│   ├── __init__.py
│   ├── __main__.py
│   ├── cli.py
│   ├── config.py
│   ├── secrets.py
│   ├── ssh.py
│   └── tui.py
└── tests/
    ├── test_config.py
    └── test_ssh.py
```

---

## `pyproject.toml`

```toml
[build-system]
requires = ["setuptools>=68"]
build-backend = "setuptools.build_meta"

[project]
name = "sshpick"
version = "0.1.0"
description = "Terminal SSH server picker"
requires-python = ">=3.10"
dependencies = [
    "click>=8.1",
    "questionary>=2.0",
    "pyyaml>=6.0",
    "keyring>=24.0",
    "keyrings.alt>=5.0",
]

[project.optional-dependencies]
dev = ["pytest>=8.0"]

[project.scripts]
sshpick = "sshpick.cli:main"

[tool.setuptools.packages.find]
where = ["src"]
```

---

## `.gitignore`

```
__pycache__/
*.py[cod]
.venv/
*.egg-info/
.pytest_cache/
dist/
build/
```

---

## `src/sshpick/__init__.py`

```python
__version__ = "0.1.0"
```

---

## `src/sshpick/__main__.py`

```python
from sshpick.cli import main

if __name__ == "__main__":
    main()
```

---

## `src/sshpick/config.py`

```python
from __future__ import annotations

import os
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional

import yaml

CONFIG_DIR = Path(os.environ.get("SSHPICK_CONFIG_DIR", Path.home() / ".config" / "sshpick"))
CONFIG_FILE = CONFIG_DIR / "servers.yaml"


@dataclass
class Server:
    name: str
    host: str
    user: str
    port: int = 22
    auth: str = "password"
    identity: Optional[str] = None
    tags: list[str] = field(default_factory=list)


@dataclass
class HistoryEntry:
    last_used: Optional[str] = None
    count: int = 0


@dataclass
class Config:
    servers: list[Server] = field(default_factory=list)
    history: dict[str, HistoryEntry] = field(default_factory=dict)

    def get(self, name: str) -> Optional[Server]:
        return next((s for s in self.servers if s.name == name), None)

    def upsert(self, server: Server) -> None:
        for i, s in enumerate(self.servers):
            if s.name == server.name:
                self.servers[i] = server
                return
        self.servers.append(server)

    def remove(self, name: str) -> bool:
        before = len(self.servers)
        self.servers = [s for s in self.servers if s.name != name]
        self.history.pop(name, None)
        return len(self.servers) < before

    def bump(self, name: str) -> None:
        entry = self.history.get(name, HistoryEntry())
        entry.count += 1
        entry.last_used = datetime.now(timezone.utc).isoformat(timespec="seconds")
        self.history[name] = entry

    def sorted_servers(self) -> list[Server]:
        def key(s: Server):
            h = self.history.get(s.name)
            if h and h.last_used:
                return (0, -datetime.fromisoformat(h.last_used).timestamp())
            return (1, s.name)
        return sorted(self.servers, key=key)


def load() -> Config:
    if not CONFIG_FILE.exists():
        return Config()
    with CONFIG_FILE.open() as f:
        raw = yaml.safe_load(f) or {}
    servers = [Server(**s) for s in raw.get("servers") or []]
    history = {k: HistoryEntry(**v) for k, v in (raw.get("history") or {}).items()}
    return Config(servers=servers, history=history)


def save(cfg: Config) -> None:
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    data = {
        "servers": [asdict(s) for s in cfg.servers],
        "history": {k: asdict(v) for k, v in cfg.history.items()},
    }
    tmp = CONFIG_FILE.with_suffix(".yaml.tmp")
    with tmp.open("w") as f:
        yaml.safe_dump(data, f, sort_keys=False)
    tmp.replace(CONFIG_FILE)
    try:
        os.chmod(CONFIG_FILE, 0o600)
    except OSError:
        pass
```

---

## `src/sshpick/secrets.py`

```python
from __future__ import annotations

import keyring
from keyring.errors import KeyringError

SERVICE = "sshpick"


def _ensure_backend() -> None:
    # WSL2 / headless: no D-Bus secret service available. Fall back to
    # keyrings.alt's EncryptedKeyring, which uses a single master password
    # to AES-encrypt a file on disk.
    backend = keyring.get_keyring()
    if "fail" in backend.__class__.__module__.lower():
        try:
            from keyrings.alt.file import EncryptedKeyring
            keyring.set_keyring(EncryptedKeyring())
        except ImportError:
            pass


_ensure_backend()


def set_password(name: str, password: str) -> None:
    keyring.set_password(SERVICE, name, password)


def get_password(name: str) -> str | None:
    try:
        return keyring.get_password(SERVICE, name)
    except KeyringError:
        return None


def delete_password(name: str) -> None:
    try:
        keyring.delete_password(SERVICE, name)
    except KeyringError:
        pass
```

---

## `src/sshpick/ssh.py`

```python
from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path
from typing import Sequence

from sshpick import secrets
from sshpick.config import Server


def _base_args(server: Server) -> list[str]:
    args = ["ssh", "-p", str(server.port)]
    if server.identity:
        args += ["-i", str(Path(server.identity).expanduser())]
    args.append(f"{server.user}@{server.host}")
    return args


def _wrap_with_sshpass(args: list[str], server: Server) -> tuple[list[str], dict[str, str]]:
    env = os.environ.copy()
    if server.auth != "password":
        return args, env
    if shutil.which("sshpass") is None:
        raise RuntimeError("sshpass not installed (apt install sshpass)")
    pw = secrets.get_password(server.name)
    if pw is None:
        raise RuntimeError(f"no password stored for {server.name!r}")
    env["SSHPASS"] = pw
    return ["sshpass", "-e", *args], env


def connect(server: Server, remote_cmd: Sequence[str] = ()) -> None:
    """Replace this process with ssh. Does not return on success."""
    args = _base_args(server) + list(remote_cmd)
    args, env = _wrap_with_sshpass(args, server)
    os.execvpe(args[0], args, env)


def run(server: Server, remote_cmd: Sequence[str]) -> int:
    """Run a one-shot command, return exit code."""
    args = _base_args(server) + list(remote_cmd)
    args, env = _wrap_with_sshpass(args, server)
    return subprocess.call(args, env=env)


def copy_id(server: Server, pubkey_path: str | None = None) -> int:
    if shutil.which("ssh-copy-id") is None:
        raise RuntimeError("ssh-copy-id not installed")
    args = ["ssh-copy-id", "-p", str(server.port)]
    if pubkey_path:
        args += ["-i", str(Path(pubkey_path).expanduser())]
    args.append(f"{server.user}@{server.host}")
    args, env = _wrap_with_sshpass(args, server)
    return subprocess.call(args, env=env)
```

---

## `src/sshpick/tui.py`

```python
from __future__ import annotations

import questionary

from sshpick.config import Config, Server


def pick(cfg: Config) -> str | None:
    servers = cfg.sorted_servers()
    if not servers:
        questionary.print("No servers yet. Run: sshpick add", style="fg:yellow")
        return None
    choices = []
    for s in servers:
        h = cfg.history.get(s.name)
        suffix = f"  (used {h.count}x)" if h and h.count else ""
        choices.append(questionary.Choice(
            title=f"{s.name}  —  {s.user}@{s.host}:{s.port}{suffix}",
            value=s.name,
        ))
    choices.append(questionary.Choice(title="[ add new ]", value="__add__"))
    choices.append(questionary.Choice(title="[ quit ]", value=None))
    return questionary.select("Connect to:", choices=choices, use_shortcuts=True).ask()


def prompt_server(existing: Server | None = None) -> Server:
    d = existing or Server(name="", host="", user="hnester")
    name = questionary.text("Name (short label):", default=d.name).ask()
    host = questionary.text("Host (IP or DNS):", default=d.host).ask()
    user = questionary.text("User:", default=d.user).ask()
    port = int(questionary.text("Port:", default=str(d.port)).ask())
    auth = questionary.select("Auth:", choices=["password", "key"], default=d.auth).ask()
    identity = None
    if auth == "key":
        identity = questionary.text(
            "Identity file:", default=d.identity or "~/.ssh/id_ed25519"
        ).ask()
    return Server(name=name, host=host, user=user, port=port, auth=auth, identity=identity)


def prompt_password() -> str:
    return questionary.password("Password:").ask()


def confirm(msg: str) -> bool:
    return bool(questionary.confirm(msg, default=False).ask())
```

---

## `src/sshpick/cli.py`

```python
from __future__ import annotations

import sys

import click

from sshpick import config as cfgmod
from sshpick import secrets, ssh, tui


@click.group(invoke_without_command=True)
@click.argument("name", required=False)
@click.pass_context
def main(ctx: click.Context, name: str | None) -> None:
    """Terminal SSH server picker. Run with no args for the menu."""
    if ctx.invoked_subcommand is not None:
        return
    cfg = cfgmod.load()
    if name:
        _connect(cfg, name)
        return
    chosen = tui.pick(cfg)
    if chosen == "__add__":
        ctx.invoke(add)
        return
    if not chosen:
        return
    _connect(cfg, chosen)


def _connect(cfg: cfgmod.Config, name: str) -> None:
    server = cfg.get(name)
    if server is None:
        click.echo(f"unknown server: {name}", err=True)
        sys.exit(1)
    cfg.bump(name)
    cfgmod.save(cfg)
    ssh.connect(server)


@main.command()
def add() -> None:
    """Add a new server."""
    cfg = cfgmod.load()
    server = tui.prompt_server()
    if cfg.get(server.name):
        click.echo(f"already exists: {server.name}", err=True)
        sys.exit(1)
    cfg.upsert(server)
    cfgmod.save(cfg)
    if server.auth == "password":
        secrets.set_password(server.name, tui.prompt_password())
    click.echo(f"added {server.name}")


@main.command()
@click.argument("name")
def edit(name: str) -> None:
    """Edit an existing server."""
    cfg = cfgmod.load()
    existing = cfg.get(name)
    if existing is None:
        click.echo(f"unknown server: {name}", err=True)
        sys.exit(1)
    updated = tui.prompt_server(existing)
    cfg.upsert(updated)
    cfgmod.save(cfg)
    if updated.auth == "password" and tui.confirm("Update stored password?"):
        secrets.set_password(updated.name, tui.prompt_password())
    click.echo(f"updated {updated.name}")


@main.command()
@click.argument("name")
def rm(name: str) -> None:
    """Remove a server."""
    cfg = cfgmod.load()
    if not cfg.get(name):
        click.echo(f"unknown server: {name}", err=True)
        sys.exit(1)
    if not tui.confirm(f"Delete {name}?"):
        return
    cfg.remove(name)
    cfgmod.save(cfg)
    secrets.delete_password(name)
    click.echo(f"removed {name}")


@main.command()
def ls() -> None:
    """List servers (plain stdout)."""
    cfg = cfgmod.load()
    for s in cfg.sorted_servers():
        click.echo(f"{s.name}\t{s.user}@{s.host}:{s.port}\t{s.auth}")


@main.command()
@click.argument("name")
@click.argument("cmd", nargs=-1, required=True)
def run(name: str, cmd: tuple[str, ...]) -> None:
    """Run a one-shot command on a server."""
    cfg = cfgmod.load()
    server = cfg.get(name)
    if server is None:
        click.echo(f"unknown server: {name}", err=True)
        sys.exit(1)
    cfg.bump(name)
    cfgmod.save(cfg)
    sys.exit(ssh.run(server, cmd))


@main.command("copy-id")
@click.argument("name")
@click.option("-i", "identity", default=None, help="Public key to install")
def copy_id(name: str, identity: str | None) -> None:
    """Install your pubkey on the server (graduates password → key auth)."""
    cfg = cfgmod.load()
    server = cfg.get(name)
    if server is None:
        click.echo(f"unknown server: {name}", err=True)
        sys.exit(1)
    sys.exit(ssh.copy_id(server, identity))
```

---

## `tests/test_config.py`

```python
from pathlib import Path

import pytest

from sshpick import config as cfgmod
from sshpick.config import Config, Server


@pytest.fixture
def tmp_config(tmp_path, monkeypatch):
    monkeypatch.setattr(cfgmod, "CONFIG_DIR", tmp_path)
    monkeypatch.setattr(cfgmod, "CONFIG_FILE", tmp_path / "servers.yaml")
    return tmp_path


def test_round_trip(tmp_config: Path):
    cfg = Config()
    cfg.upsert(Server(name="pi", host="10.0.0.1", user="hnester"))
    cfg.upsert(Server(name="prod", host="example.com", user="hnester",
                      auth="key", identity="~/.ssh/id_ed25519"))
    cfg.bump("pi")
    cfgmod.save(cfg)

    loaded = cfgmod.load()
    assert {s.name for s in loaded.servers} == {"pi", "prod"}
    assert loaded.history["pi"].count == 1
    assert loaded.history["pi"].last_used is not None


def test_sorted_recent_first(tmp_config: Path):
    cfg = Config()
    cfg.upsert(Server(name="a", host="h", user="u"))
    cfg.upsert(Server(name="b", host="h", user="u"))
    cfg.bump("b")
    assert [s.name for s in cfg.sorted_servers()][0] == "b"


def test_remove(tmp_config: Path):
    cfg = Config()
    cfg.upsert(Server(name="x", host="h", user="u"))
    cfg.bump("x")
    assert cfg.remove("x")
    assert cfg.get("x") is None
    assert "x" not in cfg.history
```

---

## `tests/test_ssh.py`

```python
from unittest.mock import patch

from sshpick import ssh
from sshpick.config import Server


def test_key_auth_args():
    s = Server(name="x", host="example.com", user="hnester", port=2222,
               auth="key", identity="~/.ssh/id_ed25519")
    with patch("sshpick.ssh.os.execvpe") as exec_, \
         patch("sshpick.ssh.shutil.which", return_value="/usr/bin/sshpass"):
        ssh.connect(s)
    prog, args, env = exec_.call_args.args
    assert prog == "ssh"
    assert "-i" in args
    assert "hnester@example.com" in args
    assert "SSHPASS" not in env


def test_password_auth_uses_env_not_argv(monkeypatch):
    s = Server(name="x", host="h", user="u", auth="password")
    monkeypatch.setattr("sshpick.secrets.get_password", lambda n: "hunter2")
    with patch("sshpick.ssh.os.execvpe") as exec_, \
         patch("sshpick.ssh.shutil.which", return_value="/usr/bin/sshpass"):
        ssh.connect(s)
    prog, args, env = exec_.call_args.args
    assert prog == "sshpass"
    assert args[:2] == ["sshpass", "-e"]
    assert env["SSHPASS"] == "hunter2"
    assert "hunter2" not in " ".join(args)
```

---

## `README.md`

````markdown
# sshpick

Terminal SSH server picker. Run `sshpick`, arrow-key through your servers, hit Enter.

## Install

Inside WSL2 (Ubuntu):

```bash
sudo apt install -y sshpass openssh-client python3-pip pipx
pipx ensurepath
git clone <your-repo-url> ~/code/sshpick
pipx install -e ~/code/sshpick
```

## Usage

```
sshpick                  # interactive menu
sshpick <name>           # direct connect
sshpick add              # add a server
sshpick edit <name>      # edit a server
sshpick rm <name>        # remove a server
sshpick ls               # plain list (for scripting)
sshpick run <name> uptime   # one-shot command
sshpick copy-id <name>   # install your pubkey, graduate to key auth
```

## Config

`~/.config/sshpick/servers.yaml` holds the server list (no passwords).
Passwords go into the OS keyring under service `sshpick`.

On WSL2 without a secret-service daemon, the first password prompt asks
you to set a master passphrase; subsequent calls in the same session
reuse it.

## Launching from PowerShell

Add to your PowerShell `$PROFILE`:

```powershell
function sshp { wsl.exe -e bash -lc "sshpick $args" }
```

Now `sshp` from PowerShell opens the menu in Windows Terminal.
````

---

## PowerShell launcher (Windows-side)

Add to `$PROFILE` (open with `notepad $PROFILE`):

```powershell
function sshp {
    wsl.exe -e bash -lc "sshpick $args"
}
```

Reload with `. $PROFILE`. Now type `sshp` in PowerShell to open the picker, or `sshp pi-living-room` to connect directly.

---

## One-time Windows setup checklist

1. **Windows Terminal** — Microsoft Store. Set it as default in Settings → "Default terminal application".
2. **WSL2 + Ubuntu** — admin PowerShell: `wsl --install`; reboot; create username.
3. **Inside WSL:**
   ```bash
   sudo apt update
   sudo apt install -y sshpass openssh-client python3-pip pipx
   pipx ensurepath
   ```
4. **Optional polish:** `starship` for a nicer prompt, `ssh-agent` autostart in `~/.bashrc`:
   ```bash
   if [ -z "$SSH_AUTH_SOCK" ]; then eval "$(ssh-agent -s)" >/dev/null; fi
   ```

---

## Verification (end-to-end)

After `pipx install -e .`:

1. `sshpick --help` prints usage.
2. `sshpick add` creates a test entry; password stored in keyring.
3. `sshpick test` connects via sshpass to a real box; Ctrl-D exits cleanly.
4. Re-launch `sshpick` — most-recent server is top of the list.
5. `sshpick copy-id test` installs the pubkey; flip `auth: key` in YAML; reconnect — no password prompt.
6. `sshpick run test "uptime"` prints uptime and exits.
7. From PowerShell, `sshp` opens the picker in Windows Terminal.
8. `pytest` passes.
