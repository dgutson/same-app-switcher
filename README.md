# same-app-switcher

A window switcher **for XFCE** (X11) that cycles only through the windows of the
focused application, shown as thumbnails.

Hold **Alt** and tap the key above **Tab** (`` ` `` on a US layout, `|` on a
Latin American one), then release Alt to switch to the selected window.

| Key | Action |
|---|---|
| Quick tap | Switch to the previous window without showing the picker |
| Key above Tab, Tab, Right, Down | Next window |
| Shift + key above Tab, Shift + Tab, Left, Up | Previous window |
| Enter, or a click | Pick the window |
| Escape | Cancel |

Only windows of the current workspace are listed.

## Requirements

- XFCE on X11. Wayland is not supported.
- Compositing enabled (*Settings → Window Manager Tweaks → Compositor*), so that
  covered windows have thumbnails. Minimised windows show an empty box with
  their title.
- No XFCE shortcut bound to Alt plus the key above Tab (check *Settings → Window
  Manager → Keyboard* and *Settings → Keyboard → Application Shortcuts*).

## Build and install

There are two implementations with the same behaviour, one in C and one in Zig.
Install one of them: both produce a program called `same-app-switcher` in
`~/.local/bin`.

Libraries, on Debian, Ubuntu, Mint or Xubuntu:

```sh
sudo apt install build-essential pkg-config libx11-dev libxrender-dev \
    libxrandr-dev libxft-dev fonts-dejavu-core
```

### C version

```sh
make
make install
```

### Zig version

Needs [Zig](https://ziglang.org/download/) 0.17.1, in addition to the libraries
above.

```sh
make zig
make install-zig
```

Use `make ZIG=/path/to/zig zig` if `zig` is not in your `PATH`.

To install elsewhere, set `PREFIX`, for example
`sudo make install PREFIX=/usr/local`.

## Run it

The program runs in the background for the whole session. To start it at every
XFCE login:

```sh
mkdir -p ~/.config/autostart
cat > ~/.config/autostart/same-app-switcher.desktop <<EOF
[Desktop Entry]
Type=Application
Name=Same-app window switcher
Exec=$HOME/.local/bin/same-app-switcher
OnlyShowIn=XFCE;
EOF
```

To start it now:

```sh
setsid -f ~/.local/bin/same-app-switcher
```

If you installed with a different `PREFIX`, change the path in both commands.

To stop it (the kernel keeps only the first 15 characters of a process name):

```sh
pkill -x same-app-switch
```

## License

[MIT](LICENSE), Copyright (c) 2026 Daniel Gutson.
