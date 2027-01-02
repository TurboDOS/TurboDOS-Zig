# MEX on TurboDOS-Zig

`MEX` is a native port of Ron Fowler's Modem Executive for TurboDOS-Zig
(RV32, RV64 and x86-64). The original 8080 program was never released as
source. This command follows the MEX1 User's Guide, the MEX+ 1.65
`MEX.HLP` command set, the MEX+ 1.46 overlay sources (`MXH-TD40.ASM` for
TurboDOS comm channels, `MXM-SM15.ASM` for Hayes dialling), and the
CompuServe B Protocol notes used by MEX CIS transfers.

The 8080 overlays are not loaded. Modem I/O is TurboDOS T-functions 34 to 40,
the same calls `MXH-TD40` used: status, input, output, baud rate, and modem
signals. Channel 0 is the default. `MEX 1` uses channel 1.

```
0A}MEX
[MEX] A0>>SET BAUD 9600
[MEX] A0>>LOAD FONE.PHN
[MEX] A0>>CALL NITEOWL
[MEX] A0>>T
```

`SET BAUD` and `SET CHANNEL` replace the overlay `SET` command. `SET CHANNEL`
was suggested in `MXH-TD40` and is implemented here. Parity stays 8N1, which
is what the comm-channel drivers provide. `SSET` covers Hayes init and
tone/pulse dialling from `MXM-SM15`.

Hayes dialling sends `ATDT` plus the number, then waits for `CONNECT`,
`BUSY`, `NO CARRIER` or carrier detect. `CALL` then enters terminal mode;
`DIAL` returns to the command prompt. `DSC` sends `+++` and `ATH`, then
drops DTR.

Phone files use the MEX form `NAME = NUMBER/comment`, as in `FONE.PHN`.
`LOAD` and `SAVE` also take `.KEY` keystring files.

Put `MEX.HLP` on the current drive for `HELP`. `INI.MEX` runs at start, as
in MEX+. `READ` files take `{n}` and `{n:default}` parameters, `SKIPIF`,
`VALUE`, `STOP`, and `;` multiple commands.

File transfer:

- `S` / `R`: Christensen / XMODEM, checksum or CRC, 1K with the `K` option
- `SB` / `RB`: MODEM7 batch
- `KS` / `KR` / `KGET` / `KPUT`: Kermit, also `KBYE`, `KFIN`, `KLOG`
- `PROTO K` or `PROTO M` sets the default for `S` and `R`
- CIS B protocol runs in terminal mode when `STAT CIS ON` and the host
  starts a transfer

Secondary options on `S`, `R`, `T`, `E` and `L` match `MEX.HLP`: `A B D E
K L Q R S T V X`. `GLOBAL` sets defaults for those options.

`CLONE` writes `MEX.CFG` with the current channel, baud, CIS and CRC
settings. The 8080 `CLONE` of a patched `.COM` is not used: this is a
native TurboDOS-Zig program.
