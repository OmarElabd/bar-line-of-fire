# Line of Fire Preview

A [Beyond All Reason](https://www.beyondallreason.info/) widget that shades where a weapon can actually hit:

| Color | Meaning |
|---|---|
| Green | The weapon can hit a target standing here. |
| Orange | In range, but a wreck, tree, rock or one of your own units would catch the shot. |
| Red | In range, but terrain blocks the shot. |

## When it shows

- **Placing a turret**, at the cursor. This also works before the game starts.
- **A single selected unit.** Turrets show by default. For other ground units (tanks, bots, ships, e.g. Razorback), turn on the **Range** button in the unit's order menu. The choice is remembered per unit type, and turrets can be switched off the same way. Nothing shows when several units are selected.
- **Coverage view**: every finished turret of your team and allies on screen. Toggle it with **F9** (or bind `/lineoffire_view`), or set it to always on.

Aircraft, rocket units (including the Juno), nukes and anti-nukes are never shown.

## How it decides

It follows the engine's own checks (RecoilEngine `Weapon.cpp` and `Cannon.cpp`):

- **Range**: direct-fire weapons lose range with height difference (`heightMod`). Cannons reach further downhill and less far uphill.
- **Terrain**: direct-fire weapons use a straight line from the muzzle. Cannons use their actual arc: low by default, high for high-trajectory weapons or units set to high arc. A shot that hits the ground within its blast radius of the target still counts.
- **Wrecks and units**: the shot's path is traced against the collision volumes of features and of allied and neutral units. Anything the weapon passes through is skipped, and aircraft in the air are ignored. BAR turrets fire at targets behind wrecks anyway, so the shot hits the wreck; that's why the engine's own line-of-fire check isn't used here.

## Install

Copy `gui_line_of_fire_preview.lua` into your BAR data folder:

```
<BAR data>/LuaUI/Widgets/gui_line_of_fire_preview/gui_line_of_fire_preview.lua
```

Then enable **Line of Fire Preview** in the widget list, or run `/luaui reload` in game.

## Options

Under **Settings → Plugin → Line of Fire Preview**, saved between games:

| Option | Default | |
|---|---|---|
| Coverage view of all turrets | Toggle with F9 | Or always on. |
| When placing turrets | On | |
| Selected units | On | Master switch for the selected-unit preview and the Range button. |
| Wrecks and units in the way | On | The orange shading. |
| Target height | 10 | Height of the target's aim point above the ground. Raise it for big targets. |
| Longest range shown | Max (no limit) | Weapons with a longer range aren't shaded. |
| Opacity | 0.18 | |

`/lineoffire_debug` reports what the wreck and unit check found for the current turret.

## Limits

- **Orange is limited:** the wreck and unit check only runs for the turret being placed or a single selected unit, not in the coverage view. It also pauses while that unit or the cursor is moving.
- **Not checked:** enemy units (the shot just hits them) and turrets that can only fire within a limited arc.
- **Simplified shapes:** collision volumes are treated as upright cylinders.
- **Muzzle height:** for a turret you're still placing, it's estimated at 75% of the model's height. Placed and selected units use the real muzzle position.
- **Spectators:** the Range button only works for players. Spectators can't give orders, so the click never reaches the widget.

## License

GNU GPL v2 or later. See [LICENSE](LICENSE).
