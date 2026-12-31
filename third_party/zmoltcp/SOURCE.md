# zmoltcp

- From: <https://github.com/hotschmoe/zmoltcp>
- Commit: `f912bbb9dd3568c9f253cb0fe7dd05a91502db94` (2026-10-29, version 0.5.4)
- Copied: 2026-12-31, only `src/` and `LICENSE`
- Licence: MIT

A TCP/IP stack in Zig without memory allocation and without C, after the design of
smoltcp. `TCPIP` (`src/user/cmd/tcpip/`) uses it. The kernel does not.

## Our changes

1. `src/fuzz/`, `src/fuzz.zig` and `src/laws.zig` are left out, and the line for
   `laws.zig` in the test block of `src/root.zig`. They are for zmoltcp's own test
   runs.
2. `src/stack.zig`: a TCP packet goes first to the socket that has its connection,
   and only then to a listening one. Without this, a second connection from the same
   place could reach the wrong socket.
3. zmoltcp takes its checks from the library zirakzigil, under the name `zv`. We
   give it a small file of our own in place of it: `src/user/cmd/tcpip/zv.zig`. The
   checks are then ordinary assertions, so a fault ends the program.

## Known limits

- It does not answer a ping of more than 1472 bytes of data (1500 with the headers).
- The first packet to a machine whose MAC address is unknown is lost, also the
  answer to a ping. It asks for the address, and the next one works.
- A connection that is half open while ARP finds nobody has no time limit. A program
  that listens has to end such a socket by itself.
