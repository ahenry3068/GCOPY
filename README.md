# GCOPY

GCOPY is a small DOS program that copies files straight from the USB stick in a Gotek floppy emulator to the hard disk. It is written in 8086 assembly for the Tandy 1000 TX.

The Gotek must run [FlashFloppy](https://github.com/keirf/flashfloppy). GCOPY uses FlashFloppy's Direct Access mode (cylinder 255) to read the stick's FAT32 file system, so files don't have to be packed into floppy images or fit on one. It never writes to the stick.

## Requirements

- A Tandy 1000 TX with a hard disk. Other PCs are untested.
- A Gotek running FlashFloppy, connected as drive **B:**.
- `max-cyl = 255` in `FF.CFG` on the USB stick.
- A FAT32 USB stick with 512-byte sectors. If it's partitioned, it needs an MBR partition table.
- A floppy image loaded on the Gotek while GCOPY runs.
- About 50 KB of free memory.

## Usage

```
GCOPY DIR [\folder]            list a folder on the USB stick
GCOPY GET \path\file [dest]    copy file(s) to dest
```

| Command | What it does |
|---|---|
| `GCOPY DIR` | List the root folder of the stick |
| `GCOPY DIR \GAMES` | List a folder |
| `GCOPY GET \GAMES\KEEN.ZIP` | Copy a file to the current folder |
| `GCOPY GET \GAMES\*.ZIP C:\DL` | Copy all matching files to `C:\DL` |
| `GCOPY GET \README.TXT C:\R.TXT` | Copy and rename a file |

- Use the 8.3 short names that `GCOPY DIR` shows. Long names appear in a form like `MYLONG~1.ZIP`.
- `*` and `?` work in the file name, but not in folder names.
- The destination can't be on A: or B:, because GCOPY controls the floppy controller while it runs.
- One `GET` copies at most 128 files.
- Copied files keep their original date and time.
- Press Esc to stop a copy. The partly copied file is deleted.
- A file with the same name at the destination is overwritten without asking.
- The errorlevel is 0 if everything worked and 1 or higher if something failed.

After GCOPY finishes, the Gotek goes back to normal floppy mode.

## Speed

Expect about 20 KB/s, or a little under a minute per MB. GCOPY prints the size, time and speed at the end of each copy.

## Building

You need MASM 4.0, LINK and EXE2BIN:

```
MASM GCOPY;
LINK GCOPY;
EXE2BIN GCOPY.EXE GCOPY.COM
```

Ignore LINK's "no stack segment" warning. `GCOPY.ASM` must keep its DOS (CRLF) line endings.

## Files

- `GCOPY.ASM`: the source code
- `GCOPY.TXT`: short instructions to keep with the program on the DOS machine
