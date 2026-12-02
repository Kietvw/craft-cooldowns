# CraftCooldowns

Reminds you when profession cooldowns are ready, on all your characters, for WoW Forever.

## Install

Copy this `CraftCooldowns` folder into your `Interface/AddOns` directory, so the result is `Interface/AddOns/CraftCooldowns/CraftCooldowns.toc`.

## Usage

Log in once on each character so the addon learns its professions and cooldowns. When a cooldown runs out, on any character, you get a chat message, a raid warning text and a sound. Cooldowns that ran out while you were offline are announced a few seconds after you log in. Reminders never interrupt a fight: one that comes due in combat is shown when combat ends.

Click the minimap button (pocket watch) for a window with every character, their professions and the time left on each cooldown. Hover it for a short list, right-click it for the settings.

### Settings

Everything can be done with the mouse. The bottom of the window and **Options > AddOns > CraftCooldowns** both have:

- **Sound**: play the raid warning sound when a cooldown is ready
- **Warning text**: show the raid warning text when a cooldown is ready (the chat message always shows)
- **Minimap button**: show or hide the minimap button. With it hidden, open the window from the **Open window** button in Options.

Settings are the same on every character: the checkboxes, where the window is and where the minimap button sits. Change them on one character and every other character has them too.

To remove a character you no longer play, click the **X** next to its name in the window and confirm.

### What is tracked

| Cooldown | Length | Listed |
|---|---|---|
| Transmute: Arcanite | about 47 hours | as soon as the character has the recipe |
| Mooncloth | about 95 hours | as soon as the character has the recipe |
| Salt Shaker | 3 days | while it is in your bags |
| Elemental transmutes (Air to Fire, Earth to Life and the rest) | 23 hours | once used, each on its own line |

It works however you craft: from the profession window, a macro or an action bar button. Iron to Gold, Mithril to Truesilver (1 hour) and Elemental Fire (10 minutes) are too short to need a reminder.

A recipe is listed before its first use once the addon sees the character has it. If Arcanite or Mooncloth is missing from the window, open that profession window once.

The addon does nothing in combat. It stops listening to the game when combat starts and catches up when it ends.

## Commands

Not needed (everything above is in the window and Options), but available:

| Command | Effect |
|---|---|
| `/ccd` | Show or hide the window |
| `/ccd options` | Open the settings |
| `/ccd minimap` | Show or hide the minimap button |
| `/ccd sound` | Turn the reminder sound on or off |
| `/ccd alert` | Turn the raid warning text on or off |
| `/ccd forget <name>` | Remove a character (not the one you are playing) |

## Limits

- Profession names are matched in English, so the profession list is only filled on English clients. Cooldowns work on any client.
- If you collapse the Professions header in the Skills tab, the game hides your professions from addons too, so the list keeps what it last saw until you expand it again.
