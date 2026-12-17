# mobparser

**Version 1.5**

A combat parser for **Final Fantasy XI** on **Ashita v4**, built for the AscensionXI private server.

mobparser reads the combat packets your game client already receives and shows them as a live damage, accuracy and DPS table for you, your party and your alliance. It keeps every fight in a local database, so you can look back over everything you've parsed.

> **Read-only.** mobparser never sends anything to the server. It only reads what your client already gets.

---

## Install

1. Download this repository (green **Code** button → **Download ZIP**) and unzip it.
2. Rename the unzipped folder to `mobparser` and put it in your Ashita addons folder:
   ```
   Ashita\addons\mobparser\mobparser.lua
   ```
   `mobparser.lua` has to sit directly inside `addons\mobparser\`, not in a subfolder.
3. In game, type:
   ```
   /addon load mobparser
   ```
4. To load it every time, add `/addon load mobparser` to your Ashita startup script (for example `Ashita\scripts\default.txt`).

On load, mobparser opens the small **mini DPS window** and prints a line in chat saying which windows are on. The full window starts closed: press **Ctrl+M** or type `/mobparser gui` to open it. Both choices are remembered.

### Optional: dlac
If you use [dlac](https://github.com/henkpoa/dlac), mobparser uses its gear stream as a backup. You don't need it, because mobparser reads your equipped gear straight from the client.

---

## Using the windows

### Mini DPS window
A small, see-through window that lists the current session only: job, name, DPS and share of the party's damage, highest first, with a coloured bar per row.

- Pets count toward their owner, same as the main table.
- It always shows the running session, even while the full window is looking at All time or a party save.
- It shows the top 6 players by damage, from your party or your alliance (share is of everyone's damage). It follows the damage / DPS tracking toggles.
- Drag the title bar to move it. Close it with its **X**, `/mobparser mini`, or the checkbox in **Settings**.

### Main table
One row per party or alliance member: damage, DPS, accuracy, crits, weaponskills, magic, job abilities and more.

**DPS** is damage divided by the group's combat time. Combat time only runs while something involves a mob (a party member acting on a mob, a mob acting on the party, a skillchain); a pause of more than 10 seconds ends a fight. Buffs, cures, Sneak/Invisible and items used on players, pets or trusts between pulls don't count as combat time (fixed in 1.5), so DPS no longer drops while you walk. Everyone shares one clock, so DPS columns compare directly.

Job abilities and spells you, your party or pets use on yourselves (Berserk, Hasso, Third Eye, Meditate, self-cures and so on) are counted too.

- **Pets count toward their owner.** An avatar's, wyvern's or automaton's damage goes on the owner's row, like a spell. Pet swings don't change the owner's own accuracy or hit counts.
- **Enemy rows** (what mobs did to your party: swings, TP moves and spells on any party member or party pet) are off by default. Turn them on in **Settings**.
- **Find box** (Player view): type part of a name to show only matching rows; separate several names with commas (`lift, bob`). It hides rows only -- totals, Report and the mini window still count everyone. Remembered between sessions; **x** clears it.
- **Alliance:** players in parties 2 and 3 are tagged **[P2]** / **[P3]** after their name. **Party: All / P1 / P2 / P3** next to the Find box shows one party only (hides rows only, like Find; remembered). Data from before alliance tracking counts as P1. To see a full 18-player alliance in the table, raise the player rows setting to 18.

### Session, All time and Party saves
Use the selector at the top of the window:

| Choice | Shows |
|---|---|
| **Session** | Everything since you loaded the addon, zoned (when Clear on zone is on) or clicked **Clear data** |
| **All time** | Your whole history from the database. Large histories load over a few seconds. |
| **Party saves** | A snapshot of an earlier session. Pick one from the dropdown. |

Every time a session is cleared (zoning, **Clear data**, `/mobparser wipe` or unloading), mobparser saves it as a party save first, so nothing is lost. You can turn this off in **Settings**.

### Isolation (Iso)
Click **Iso** on any row to see that player's full breakdown:

- **Physical**: melee swings, with one line per weaponskill
- **Per enemy**: totals against each mob, including pet damage
- **Magic**, **Job abilities**, **Additional effects** and **Skillchains**
- **TP moves** and **Damage taken** (for any party member, not only you)
- **Pets**: one line per pet, or tick **By summon** to break it out by pet (Ifrit, Garuda and so on), each with its blood pacts and TP moves. When a pet move matches one of the owner's job abilities (a blood pact, say), the Job abilities table also shows its **Pet dmg**, **Pet avg** and **Pet high**.

**Filters** in Iso (stack them together):
- **Main / Sub / Ranged / Ammo**: only swings made with a given weapon (your own character only)
- **Monster**: one mob by name, or one specific spawn of it
- **Food**: one food, or **(no food)** (your own character only)
- **Buff** + **with / without**: rows with (or without) one buff, whatever else was up
- **Buff set**: one exact combination, e.g. `Haste,Berserk`, or **(no buffs)**
- **Reset filters** clears them all

While a Food or Buff filter is on, only rows recorded since food/buff tagging started count, and pet rows drop out (they aren't tagged).

Click **< Full list** to go back.

### XP
Click **XP** next to Group by to see experience and Limit Points per kill instead of the damage table. It follows the Session / All time selector (party saves don't hold XP).

- Top line: kills, XP and XP per kill, LP and LP per kill, best chain, and XP/hr (Session only, from your first kill).
- One section per job (with the level range), and a table per mob: kills, XP, XP/kill, LP, LP/kill and best chain.
- Only your own XP is counted. One XP message is one kill.
- Click **Player** or **Event type** to go back to the damage table.

### Buttons
| Button | What it does |
|---|---|
| **Save export** | Writes a timestamped JSON snapshot of the session. The session stays in place. |
| **Clear data** | Clears the session (click twice to confirm). It's kept as a party save. |
| **Manage data** | Delete party saves and All time events: tick rows (shift-click for a run) or type a From / To date. Deletes are permanent and need a second click. |
| **Settings** | Opens the settings window |

### Settings
- How many player rows to show (1–18)
- Show the job column
- Show enemies (what mobs did to your party)
- Track alliance members, parties 2 and 3 (on by default; off = your own party only)
- Open the full window when mobparser loads (off by default)
- Show the mini DPS window (on by default)
- **Switch to mini window**: closes the full window and opens the mini (`/mobparser gui` brings the full window back)
- Clear session data on zone
- Make a party save when the session is cleared
- Chat channel for reports (say, party or linkshell)
- Tag your rows with your food + buffs (on by default)
- Per-stat display and tracking toggles
- Row colors (color editor, or reset to black and grey)

Settings are saved in `Ashita\config\addons\mobparser\settings.lua`.

---

## Commands

| Command | What it does |
|---|---|
| `/mobparser gui` | Show or hide the full window |
| `/mobparser mini` | Show or hide the mini DPS window |
| `/mobparser bind <key>` | Change the window key (see below) |
| `/mobparser report [say\|party\|linkshell]` | Post the damage table to chat. With no channel it uses the one set in Settings. |
| `/mobparser export` | Write a timestamped JSON snapshot. The session is kept. |
| `/mobparser wipe` | Clear the session. It's kept as a party save, and the all-time database isn't touched. |
| `/mobparser status` | Session size, database, XP log and party-save status |
| `/mobparser debug [on\|off]` | Turn the debug log on or off until the next reload |
| `/mobparser reclassify` | Re-check the all-time database and every party save with the current rules: events saved as unknown by an older version get their proper type, and numbers that were never damage (a buff's status ID, Despoil's item, Harvest's MP, Mug's gil...) stop counting as damage. Runs in the background and says when it's done. Keeps the old files as backups. |
| `/mobparser buffs` | Food/buff tagging: shows what's up on you now, which of it is tagged, and the tag list. `buffs on\|off`, `buffs add <name>`, `buffs remove <name>`, `buffs reset` |
| `/mobparser help` | List the commands and show the current window key |

### Food and buffs
Every row about you (your own actions, and mob attacks on you) records the food you'd eaten and the combat buffs you had up. The food name is caught when you eat; chat shows `food: <name>` to confirm. The buff list (Haste, Protect, Berserk, Hasso, Resonance...) can be changed with `/mobparser buffs add|remove`. Use `/mobparser buffs` with a buff up to see its exact name. These tags are saved in the database, party saves and exports, and drive the Food / Buff filters in Iso.

### Window key
The default is **Ctrl+M**. Change it with `/mobparser bind`:

```
/mobparser bind ^p     Ctrl+P
/mobparser bind !p     Alt+P
/mobparser bind +f9    Shift+F9
/mobparser bind none   no key (use /mobparser gui instead)
/mobparser bind        back to Ctrl+M
```

Prefixes: `^` Ctrl, `!` Alt, `+` Shift, `@` Win. Keys: a letter, a digit or F1–F12.
mobparser never takes a key another addon already uses. If the key is taken, it tells you and leaves it alone. The key does nothing while the chat line is open.

---

## Where your data goes

Everything stays in the addon folder on your PC:

| Path | Contents |
|---|---|
| `db\events.jsonl` | All-time database of every combat event |
| `db\gear.jsonl` | The gear you had on, matched to those events |
| `db\xp.jsonl` | Every XP / Limit Points gain: amount, chain, mob, job and level, zone |
| `db\saves\` | Party saves, one file per cleared session |
| `mobparser_snapshot_*.json` | Files written by **Save export** or `/mobparser export` |
| `debug_log.txt` | Only written while `/mobparser debug on` is set |
| `db\events.jsonl.pre-reclassify-*.bak` | Backup left by `/mobparser reclassify`. Delete it once you're happy with the result. |
| `db\saves\*.pre-fix-*.bak` | Party-save backups left by `/mobparser reclassify` (only saves it changed). Delete them once you're happy. |

- **To reset everything:** unload the addon, then delete the `db` folder.
- **To remove party saves or old events:** use **Manage data** in the window. (It doesn't touch `db\xp.jsonl`; delete that file to reset XP history.)
- **To update mobparser:** replace the `.lua` files and leave `db\` alone. Your history carries over. After updating, run `/mobparser reclassify` once so older events pick up the new rules.

---

## Troubleshooting

- **The full window doesn't open:** it's off at load by default. Type `/mobparser gui`, or tick **Open the full window when mobparser loads** in Settings. If the GUI hit repeated errors, it turns itself off, and `/mobparser gui` turns it back on.
- **Ctrl+M does nothing:** another addon may already use it. Pick another key with `/mobparser bind <key>`.
- **All time looks empty:** it loads over a few seconds. `/mobparser status` shows whether it's still loading.
- **Something looks wrong in the numbers:** turn on `/mobparser debug on`, reproduce it, and include `debug_log.txt` and the party save from `db\saves\` with your report.

---

## Credits

The mini DPS window started as a contribution from Daniel.

## License

MIT. See [LICENSE](LICENSE).
