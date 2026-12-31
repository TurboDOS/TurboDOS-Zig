# Random numbers

Keys need random numbers that nobody can guess. The kernel gives them to programs with
function 267, in a system with the module `RNDMGR`. The files for QEMU and the PC in
`sys/` have it. This is an addition: the TurboDOS manuals have no such function.

## Where they come from

| Machine | Source |
| :--- | :--- |
| QEMU, all three CPUs | The entropy device: `-device virtio-rng-device` (RV64, RV32) or `-device virtio-rng-pci` (x86-64) |
| QEMU RV64 and RV32 without that device | The 32-byte seed that QEMU puts into the device tree at each start |
| x86-64 | `RDSEED`, or `RDRAND` on a CPU without it, mixed with the entropy device if there is one |
| Pano Logic G1 | None yet: a `.GEN` file with `RNDMGR` is refused |

The hardware gives the key of a ChaCha8 generator, which replaces its key after every
use. More from the hardware is mixed in at every call when there is some.

If there is no source, there are no random numbers, and the function says so. The clock
alone is too easy to guess, so it never replaces a source. QEMU's usual x86-64 CPU
without KVM has neither instruction: give that machine `-device virtio-rng-pci`, or
`-cpu max` or `-cpu host`.

**Snapshots:** two machines that go on from the same snapshot with memory can get the same
numbers, always without an entropy device, and for a moment also with one. Don't make a key
for SSH right after that.

`TCPIP` takes its start values for sequence and port numbers from here too, and from the
clock where there is no source.

## Function 267

`267` takes the address and the length, 1 to 256 bytes.

| Result | Meaning |
| :--- | :--- |
| 0 | The bytes are there |
| 0xFF | No random numbers: no source, or its first bytes have not come yet |
| 0xFFFF | Bad address or length, or a system without `RNDMGR` |

Zig programs use `libtdos.random.fill`, which takes any length.

## Tests

`python3 tests/run_random.py` starts each machine with the entropy device, without it, and
on x86-64 with a CPU that has the instructions. It checks that the numbers differ at each
start and that ones and zeros are equally frequent. That finds gross faults. It does not
prove that a source is good.
