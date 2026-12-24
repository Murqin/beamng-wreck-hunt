# Hurdalarım Peşimde

> [!CAUTION]
> Developed with the help of AI coding agents. Bug reports and suggestions are welcome in [Issues](https://github.com/Murqin/beamng-wreck-hunt/issues).

A BeamNG.drive mod where every car you wreck comes back and hunts you. The in-game text is Turkish.

![The wrecks catching up with the player](images/chase.jpg)

- Crash, pick another car, and the old one is repaired and sent after you
- 1 to 20 hunters; once the pack is full, each new wreck replaces the oldest one
- Every third wreck comes at you head-on
- Hunters drive with hazards and high beams on, and honk when they get close
- Put the finish wherever you look with the free camera; the mod remembers it for each map
- Ordinary traffic can be made reckless, from "Normal" to "Psikopat"
- The end screen lists every car you wrecked

![The end screen with the list of wrecked cars](images/escaped.jpg)

## Kurulum ve oynanış

1. [Releases](https://github.com/Murqin/beamng-wreck-hunt/releases) sayfasından `wreckhunt_murqin.zip` dosyasını indir, açmadan BeamNG'nin `mods` klasörüne at.
2. Serbest sürüşte bir harita aç, arabaya bin, **F3**'e bas.
3. Bitiş istiyorsan Shift+C ile kamerayı oraya uçur, yere bakıp **BAKTIĞIM YERİ BİTİŞ YAP**'a tıkla. Shift+C ile arabana dön.
4. **BAŞLAT**'a tıkla. Kaza yapınca araç menüsünden yeni araba seç; eskisi birkaç saniye sonra peşinde.

Reset atmak kaza sayılmaz. **F4** son kazayı iptal eder. Mod kariyerde çalışmaz.

![The menu and the finish marker](images/menu.jpg)

## Install

Download `wreckhunt_murqin.zip` from [Releases](https://github.com/Murqin/beamng-wreck-hunt/releases) and drop it into the BeamNG `mods` folder without unpacking it. Load a map in freeroam and press F3. Tested on BeamNG.drive 0.41.

## Build

The mod is plain Lua and JSON. Zip the contents of `mod/`:

```bash
mkdir -p dist && cd mod && zip -r ../dist/wreckhunt_murqin.zip .
```

## License

[MIT](LICENSE)
