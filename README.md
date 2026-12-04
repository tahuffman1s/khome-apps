# khome apps

Apps for [khome](https://github.com/tahuffman1s/khome), the e-reader home screen for
jailbroken Kindles and PocketBooks. khome lists this repository in **Apps → Get apps**
by default; anyone can make their own repository the same way, and khome users add it
under **Get apps → Repositories** as `owner/name`.

## How it works

- Each app is a folder in `apps/`.
- Every push to `main` that changes an app runs `.github/workflows/release.yml`: it
  zips every app (`tools/build.py`) and publishes a GitHub release with the zips and an
  index, `apps.json`, listing each app with its download address, size and sha256.
- khome reads `https://github.com/<owner>/<name>/releases/latest/download/apps.json`
  over HTTPS, and only installs a download whose size and sha256 match the index.

## Making an app

```
apps/myapp/
  app.json    what the app is
  main.lua    what it does
  icon.svg    its tile's picture (optional; 48×48, black lines on transparent)
```

`app.json`:

```json
{
  "id": "myapp",
  "name": "My app",
  "version": "1.0.0",
  "description": "One sentence about what it does.",
  "author": "you",
  "icon": "icon.svg",
  "devices": ["kindle", "pocketbook"],
  "min_khome": "0.2.0"
}
```

- `id`: the folder's name; lowercase letters, digits, `-` and `_`.
- `version`: numbers and dots. Raise it for every change, or khome won't offer the update.
- `icon`: a file in the folder (`.svg` or `.png`), or the name of one of khome's own
  icons. Optional.
- `devices`: leave it out if the app works everywhere.
- `min_khome`: the oldest khome the app works with. Optional.

`main.lua` returns a table with `open(ctx)`, and optionally `available(ctx)` (return
false to hide the tile on a device where the app can't work):

```lua
local _ = require("gettext")

return {
    open = function(ctx)
        local Kit = ctx.Kit
        Kit.push(Kit.Page:new{
            title = ctx.app.name,
            rows = function()
                return { Kit.textRow(_("Hello from my app.")) }
            end,
        })
    end,
}
```

What `ctx` holds:

| | |
|---|---|
| `ctx.app` | the app's `app.json` (checked), plus `dir` |
| `ctx.dir` | the app's folder on the device |
| `ctx.shell` | khome's screen (tabs, status bar) |
| `ctx.Kit` | khome's UI kit: `Page`, `row`, `toggleRow`, `choiceRow`, `textRow`, `sectionHeader`, `push`, `pop`, `message`, `error`, `confirm`, `input`, `busy`, … (see `plugins/khomeui.koplugin/khomekit.lua` in khome) |
| `ctx.setting(name)`, `ctx.saveSetting(name, value)` | the app's own settings |
| `ctx.require(name)` | another `.lua` file of the app's folder |
| `ctx.args` | what the app was opened with, or nil (khome's Store opens the Browser with `{ url = "https://…" }`) |

An app runs inside khome, which runs inside KOReader: every KOReader and khome module
can be required. Follow khome's rules for the screen (plain words, big touch targets, no
animation) — the [khome repository](https://github.com/tahuffman1s/khome) has them in
`CLAUDE.md` under "One interface for everyone".

`apps/sysinfo` is a small, complete example.

### Trying an app before publishing it

Copy the app's folder to the device, into the `khome-apps` folder of KOReader's
folder (`koreader/khome-apps/myapp/` on a Kindle's storage,
`applications/koreader/khome-apps/myapp/` on a PocketBook's), and restart khome.

### Tests

`tools/tests/` holds the tests of the apps here. The Browser's:

```sh
luajit tools/tests/browser_html.lua                    # reading pages, addresses, forms, ad blocking
luajit tools/tests/browser_engine.lua                  # the full web view: keyboard, switches, what it reports
luajit tools/tests/browser_kindle.lua                  # the full web view on a Kindle: talking to the engine, starting it
KHOME=/path/to/khome sh tools/tests/browser_emu.sh     # the screens, in khome's emulator
```

The last serves `tools/tests/browser_site/` from this machine, walks through the app
and writes a screenshot of every screen to `/tmp/browser-emu-out`.

The Weather's:

```sh
luajit tools/tests/weather_forecast.lua                # reading forecasts, units, times, pictures
KHOME=/path/to/khome sh tools/tests/weather_emu.sh     # the screens, in khome's emulator
```

The last serves a made-up forecast from this machine in place of the weather service,
and writes its screenshots to `/tmp/weather-emu-out`.

The News':

```sh
luajit tools/tests/news_feed.lua                       # reading feeds, dates, addresses, an article's text
KHOME=/path/to/khome sh tools/tests/news_emu.sh        # the screens, in khome's emulator
```

The last serves `tools/tests/news_site/` from this machine and writes its screenshots
to `/tmp/news-emu-out`.

## Making your own repository

1. Click **Use this template** on GitHub (or copy `tools/` and `.github/`).
2. Put your apps in `apps/` and push to `main`. The workflow publishes a release.
3. Optionally set a repository variable `KHOME_REPO_TITLE` to the name khome shows.
4. Tell people to add `your-name/your-repo` in **Get apps → Repositories**.

Apps run with khome's rights (on a Kindle that is root). khome warns before adding a
repository; only add ones you trust, and only publish apps you'd run yourself.
