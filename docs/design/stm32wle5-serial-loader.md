# Wio-E5 serial loader

Covers: examples/stmicro/stm32/src/wio_e5/loader/, port/stmicro/stm32/src/hals/STM32WLE/flash.zig

Sources: "RM" is RM0461 Rev 11, "DS" DS13105 Rev 12, "ES" ES0506 Rev 5, "AN" is ST's AN3155 Rev 22, the serial
bootloader protocol, and "SCH" Seeed's schematic "LoRa-E5 Dev Board v1.0".

## Purpose

A small resident loader for the Wio-E5 Development Kit. A host replaces the image over the board's USB serial
port, whatever that image does, also when it hangs or sleeps, and nobody touches the board. Without it, every new
image needs a debug probe, because the chip's own ROM bootloader is not reachable over USB ([port
design](stm32wle5.md#flashing-and-recovery)).

The DTR line of the USB serial chip reaches the reset pin, so the host resets the chip itself. The loader listens
for it for half a second after every reset, whatever the cause. So an image needs no code for the loader, only
another start address, and the host needs to know nothing about the state of the chip. The button RST does the same.

It speaks a subset of the protocol of ST's ROM bootloader. A small host tool comes with it. It is opt-in: the
ordinary board target links at the start of flash and knows nothing about it. The loader does not authenticate
images, run them from RAM, change option bytes or update itself.

## Code map

- `examples/stmicro/stm32/src/wio_e5/loader/protocol.zig`: the session, over an interface for bytes, time and
  flash. No hardware access, so it runs in host tests.
- `examples/stmicro/stm32/src/wio_e5/loader/main.zig`: UART, clock, flash, jump to the image.
- `examples/stmicro/stm32/src/wio_e5/loader/upload.py`: the host side.
- `examples/stmicro/stm32/src/wio_e5/loader/install.cfg`: the installation with OpenOCD.
- `port/stmicro/stm32/src/hals/STM32WLE/flash.zig`: page erase and double-word programming.
- `port/stmicro/stm32/build.zig`: board target `wio_e5_dev_serial`, the board linked behind the loader.
- `port/stmicro/stm32/src/boards/WIO_E5_DEV.zig`: the board marker in every image for this board.
- `WioE5_Serial_Blinky` in `examples/stmicro/stm32/build.zig`: the ordinary blinky, behind the loader.

## Contract between loader and image

| Item | Value |
| --- | --- |
| Loader | flash pages 0 to 3, 8 KiB from 0x08000000. The linker rejects a larger one |
| Image | linked at 0x08002000, 248 KiB. Its vector table comes first |
| Reset | every reset runs the loader. A valid image starts half a second later. If a 0x7F arrives in that time, a session starts instead. It ends with a reset, and so with another half second, or with `Go`, which starts the image at once |
| Sleep | an image may use every low-power mode, because the reset pin ends each of them. A wake from Standby is not a reset: the clock may be slower and the radio may be running (RM 6.4.31). The loader knows it by `C1SBF` (RM 5.5.17), clears that and resets the chip, so the half second follows as after any reset, and the image cannot tell that it was in Standby. A wake from Shutdown is a power-on reset (RM 5.4.11) |
| DTR | the edge that asserts it resets the chip. Many programs do that when they open the port. Then the loader listens, and the image starts again half a second later |
| State at the start of the image | as after the reset, except: `VTOR` points to the image, the flash caches were reset, RAM the loader used is changed. No interrupt is pending or enabled. No reset and no upload touches the backup domain: an RTC that an earlier image has started goes on, and its flag ends Standby and Shutdown at once. An image that sleeps in them clears what it finds there |
| Reset flags | the loader does not touch them. They add up until the image clears them (RM 6.4.31), so the image sees every cause since then, among them the software resets of the loader. An image that wants to know why it was reset clears them at each start and takes a software reset next to another cause as the loader's |
| Option bytes | the independent watchdog starts by software, since the loader does not serve one, boot from flash, read protection level 0. The installation sets the first two and checks the last |
| Serial port | PB7, where the loader receives, is also on the Grove UART and on the headers J7 and J11 (SCH). During an upload nothing else may drive it, on any of them |
| Serial format | 8 data bits, even parity, one stop bit, 9600 to 115200 baud. The host's first byte sets the speed. It has nothing to do with the image's console |
| Board marker | an ELF note, section `.note.microzig.board`, with the text `wio_e5_dev`. Only the host tool reads it. It is not loaded, so it takes no flash |

An image may do anything to the chip except change the option bytes or the loader's pages. The install step
write-protects the pages (RM 3.5.3), so that a stray write cannot remove the way back.

## Invariants

- Every session starts with a reset, a wake from Standby included. The clock is then MSI at 4 MHz (RM 6.4.1), and the loader
  leaves it so. Only the USART runs from HSI16, because 4 MHz is too coarse for its speed
  (see [Timing budget](#timing-budget)). HSI16 needs no accuracy: the measured speed is in its own periods.
- Every way out of the loader except the jump is a software reset. So nothing the loader meets can leave it in a
  state in which it does not listen: a damaged command, an idle session and a fault all lead back to `listen`.
- A command is damaged by a receive error, a wrong complement or checksum, more pages than the chip has, or a
  pause of 1 s before its end. The loader then drops everything it receives until the line was quiet for 50 ms, and
  resets the chip. The host sends nothing more until it has an answer, so no byte of the command is ever taken for
  a new session. A host that gets no answer, or one it does not expect, starts over with an erase.
- A command that arrived intact but is unknown or not allowed is refused with a NACK, and the session goes on.
- The handlers of the NMI and of every fault reset the chip. The loader reads the image area only on a host's
  command, or when it is about to start the image. A page whose programming or erase was cut short can hold an
  uncorrectable ECC error, whose read raises an NMI (RM 3.3.3). The host then still gets half a second after each
  of those resets, in which it can erase the page, as ES 2.2.5 asks.
- Every wait for the hardware has an end, and the end of one is a software reset. If the loader hangs all the same, the
  host resets the chip as it does with an image.
- The loader does not touch the radio. Every reset of the CPU puts it in reset (RM 6.4.31), so it cannot go on
  transmitting while an image is replaced.
- There are three limits. `listen` ends 500 ms after the reset if there is a valid image. The image is checked once, when that
  time has passed. Without a valid one `listen` has no limit from then on and goes on taking bytes. A
  session ends 10 s after the last byte of the last answer was handed to the FIFO, if no command has begun.
  The ACK for the first 0x7F is an answer too. A command that has begun has 1 s for its second byte, and 1 s for
  each argument, counted from the ACK before it.
- Every poll reads the clock once, before it looks for a byte. If the limit of the phase has passed at that
  reading, the poll acts on the limit and takes no byte, whether or not one is waiting. So a limit is about when the
  loader looks and not about when a byte arrived, and is exact to one poll: a byte that waits when the limit is found is lost, and one
  that comes just after the limit, in the poll that read the clock before it, still counts. The host repeats its 0x7F, and leaves far
  less than a second inside a command.
- Every page is read back as erased before its erase counts as done.
- An erase or a write that touches anything outside the image area is refused before it starts.
- The host tool checks the file, its board marker included, before it touches the chip. So a file for another
  board does not cost the installed image.
- Every double word is read back and compared before the write is acknowledged.
- An image starts only if its first word, the initial stack pointer, is a multiple of 8 above 0x20000000 and
  at most 0x20010000, the end of RAM, and its reset vector is an odd address inside the image area. Without
  one the loader keeps listening.
- An upload that is interrupted between its first erase and its last write leaves no image that starts. The host
  erases every page first, beginning with the one that has the vectors, and writes the start of the image last,
  after the rest was read back. The loader programs each write from its end to its start, so the first double
  word, with the two vectors that are checked, comes after everything else. Until then it reads as erased and
  fails the check. The exception is a reset within the 25 ms in which the first page is erased, which may leave
  anything there (RM 3.3.6), even a damaged image that starts. The loader's own pages are not touched, so the next
  upload replaces it like any other image that hangs.
- An erase reads nothing of the page before it. A page that a reset has left with an uncorrectable error resets
  the chip when it is read, and could never be erased otherwise.
- A double word of ones is not programmed. It reads the same as an erased one, but could not be programmed again
  (ES 2.2.2), and an image may keep data in a gap of its own file.
- The transmit pin is connected only once the USART drives it. A USART that is off pulls its pin low, which the
  host takes for a byte.
- The loader has its own `init`, which starts SysTick and nothing else: `hal.init` would change the clock and
  clear the reset flags. SysTick counts without its interrupt.
- The loader turns off MicroZig's stack guard. Its region in the memory protection unit would still be there when
  the image runs.
- The image is started from two places, the end of the window and `Go`. Both wait for `TC`, reset GPIOB and USART1
  through the RCC and stop their clocks and HSI16, stop SysTick, clear the three fault
  enables that MicroZig's startup sets in `SHCSR`, set `VTOR`, load the stack pointer and
  jump.
- Every speed measurement starts from a USART that was reset through the RCC. That empties the FIFO and clears
  every flag, and a nonzero `BRR` is written before the measurement is enabled (RM 33.5.9).

## Design tables

The first three tables describe the session, the others the commands, the flash driver, the times and the
rules.

### Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `listen` | USART1 measuring the speed of the first byte | any reset; after a wake from Standby there is one first | 0x7F received cleanly: ACK, `command`. 500 ms passed and a valid image: jump | loader |
| `command` | USART1 receiving | end of `listen`, `answer` with nothing more to receive | two bytes, the code and its complement: `answer`. A receive error, or 1 s between the two: `quiet`. 10 s without the first: reset | host |
| `receive` | USART1 receiving | `answer`, when the ACK was sent and the command needs an argument | one argument with its checksum or complement received: `execute` if it is the last one of an erase or a write and is accepted, else `answer`. A receive error, too many pages in an erase, or 1 s without the whole argument: `quiet` | host |
| `execute` | flash erasing or programming; the CPU stalls while it reads flash | valid erase or write arguments | flash idle again: `answer` | loader |
| `answer` | USART1 sending. The host sends nothing until it has the answer | end of `command`, `receive` or `execute` | last byte handed to the FIFO: `quiet` after the NACK for a wrong complement or checksum, `receive` after an ACK if the command needs an argument, jump after the last ACK of a `Go`, else `command` | loader |
| `quiet` | USART1 receiving, and sending the rest of a NACK | a damaged command | 50 ms without a byte: reset | loader |

### Ownership

The loader polls and has no interrupt, so all session state belongs to the main loop. It extends SysTick's 24 bits
when it reads the clock, which is far more often than the four seconds one round takes, except during an erase, when no
limit runs. The flash controller owns the flash while `BSY` is set, and the main loop waits for it.

### Events × phases

| Event | `listen` | `command` | `receive` | `execute`, `answer` | `quiet` | Cleared |
| --- | --- | --- | --- | --- | --- | --- |
| byte received | 0x7F: start a session. Anything else, or a speed that cannot be measured: reset the USART and measure again. The window does not restart | first or second command byte | argument | impossible, the host waits for the answer. The FIFO keeps it for the next phase | dropped, the 50 ms start again | by reading it |
| framing, parity or noise error | as another byte | `quiet` | `quiet` | found in the next phase | as a byte | `ICR`, before the byte is read |
| overrun | as another byte | `quiet` | `quiet` | found in the next phase | as a byte | `ICR`. It is reported before any further byte is returned |
| error of a page erase or of programming, `error.Suspended` included | impossible | impossible | impossible | NACK | impossible | before the next operation (RM 3.3.7, 3.3.8) |
| NMI: uncorrectable ECC error in a flash read (RM 3.3.3) | when the window has ended and it reads the vectors: reset | impossible | reading the vectors for a `Go`: reset | reading for a `Read Memory`, for the check that flash is erased before a write, or for a read back: reset | impossible | by the host: session, erase |
| time limit | 500 ms: jump, or on in `listen` without a valid image | 10 s for the first byte: reset. 1 s for the second: `quiet` | 1 s for the argument: `quiet` | none: bounded by the hardware and the speed | 50 ms: reset | n/a |
| second 0x7F, from a host that repeated it too early | as the first | taken as a command, which its next byte does not complement: NACK, `quiet` | n/a | as any byte | dropped | by reading it |
| any reset | `listen` | `listen` | `listen` | `listen`; the page may hold a partial write | `listen` | n/a |

### Commands

Every command is a code and its complement; a wrong complement or another code gets a NACK. Otherwise the first
answer is an ACK. Checksums are the XOR of AN section 3. After the NACK for a wrong complement or checksum the
loader is in `quiet`, after any other NACK in `command`. The arguments of each command:

- Read Memory: address and checksum, ACK; count minus one and its complement, ACK followed by the data.
- Go: address and checksum, ACK.
- Write Memory: address and checksum, ACK; count minus one, data and checksum, ACK when the flash holds the
  data.
- Extended Erase: one argument, below, ACK when the flash is erased.

| Command | Accepted | Refused with a NACK |
| --- | --- | --- |
| 0x00 Get | 7, version 0x31, the seven codes of this table, ACK. The 7 counts the version and the codes, minus one, and not the ACK | |
| 0x01 Get Version | version 0x31, two zero bytes, ACK | |
| 0x02 Get ID | 0x01, 0x04, 0x97, ACK: the chip's ID 0x497 | |
| 0x11 Read Memory | 1 to 256 bytes inside flash | any other address, bad checksum, bad complement of the count |
| 0x21 Go | the start of the image area, with a valid image | any other address, no valid image, bad checksum |
| 0x31 Write Memory | 4 to 256 bytes, a multiple of 4, inside the image area at a multiple of 8. A last half double word is filled with 0xFF. The flash there has to read as erased | other address or length, bad checksum, flash that does not read as erased, flash error, wrong data on read back |
| 0x44 Extended Erase | the page count minus one and the pages, all in the image area, or the code 0xFFFF for all of it | a page of the loader or beyond flash, codes 0xFFFE and 0xFFFD, bad checksum, flash error. More pages than the chip has: no answer, `quiet` |

### Entry points × phases of the flash driver

| Call | idle | operation running | suspended by `PESD` |
| --- | --- | --- | --- |
| `erase_page`, `write` | run, blocks until done | started by other code: wait for its end, then run. By this driver: impossible, the calls block and are not for interrupts | `error.Suspended`, whether or not an operation is queued, and nothing is changed |

In the loader the suspended column cannot occur: every reset clears `PES`, and the loader never sets it.

Every operation is polled, with `EOPIE` and `ERRIE` clear, so the flash raises no interrupt and none is left
pending. In this mode `EOP` and `OPERR` are never set (RM 3.7), and the driver does not wait for the `EOP` of RM
3.3.8. An operation goes like this:

1. Return `error.Suspended` if `PESD` is set. Only then wait until `BSY` is clear, and check `PESD` again in
   every turn of that wait. An erase that was requested while the image had set `PES` keeps `BSY` set until
   `PES` is cleared (RM 3.6, 3.8.5), so waiting for `BSY` first could last forever.
2. Clear all error flags by writing ones to them.
3. Set `PER`, the page and `STRT`, or set `PG` and write the two words.
4. Wait until `BSY` is clear, then clear `PER` or `PG`. This wait ends: a suspension lets an operation that has
   started finish (RM 3.6), and nothing sets `PES` between steps 1 and 3, because the calls are not for use
   while an interrupt handler can set it.
5. Any of `PROGERR`, `WRPERR`, `PGAERR`, `SIZERR`, `PGSERR`, `MISSERR` and `FASTERR` is an error of the
   operation.
6. After a write, read the double word back and compare it. After an erase, check that the whole page reads as erased. This finds what
   only `OPERR` would report.

`erase_page` and `write` do one page and one double word, so that a caller can do other work in between.

The driver writes the two keys only while `LOCK` is set and locks the control register again after each call,
so a wrong key sequence cannot occur. If something else in an image has caused one, the next attempt to unlock
raises a HardFault until a reset (RM 3.3.6). After each erase or write, once `BSY` is clear, it turns both
flash caches off, resets them and turns them on again (RM 3.8.1), so that a read back sees the flash.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Listen window | 500 ms at 4 MHz | design choice: room for four attempts of the host | `listen` |
| Time between two attempts of the host | 100 ms: the ACK takes 1 ms, the rest is the latency of USB | design choice | host tool |
| Pulse on DTR | released for 50 ms, so that the capacitor can charge through the pull-up in the chip, then asserted for 10 ms: 100 nF and at most 55 kΩ make 5.5 ms | SCH, DS, characteristics of the reset pin | host tool |
| Speed measurement | 16 to 65535 clocks per bit: 244 baud to 1 Mbaud at 16 MHz | RM 33.5.9 | `listen` |
| Speed error | 2.5 % allowed. At 115200 baud a bit has 139 periods of HSI16, so whole ones cost less than 0.8 %. With the 4 MHz of the CPU they would cost up to 2.9 %, depending on where the clock is in its tolerance, and the receiver takes 3.03 % in all | AN section 2, RM Table 233 | serial format |
| Time to fill the receive FIFO | 760 µs, 3000 clocks, for eight bytes at 115200 baud | eleven bits per byte | `receive` loop |
| Longest answer | 295 ms for 257 bytes at 9600 baud | eleven bits per byte | host timeout |
| Page erase | 24.5 ms at most | DS, flash characteristics | host timeout |
| Programming 256 bytes | 2.9 ms at most, 90.8 µs per double word | same | host timeout |
| Time between two polls | below 0.1 ms, except in `execute`. A limit can be exceeded by this much | a limit for the implementation | time limits, `receive` loop |
| One argument | at most 259 bytes, 297 ms at 9600 baud, against a limit of 1 s | eleven bits per byte | `receive` |
| Erasing the image area | 3.1 s at most for 124 pages, plus reading each page back, 1 to 2 ms at 4 MHz | same | host timeout of 10 s |

### Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| AN section 3 | an unknown command or a wrong complement gets one NACK | `unknown commands` |
| none, the loader's own | after each kind of damaged command nothing more is answered, and the chip is reset once the line has been quiet for 50 ms in `quiet`. A pause before `quiet` does not count | `damaged commands` |
| AN 3.4 | the length of a read is checked against its complement | `read memory` |
| AN 3.5 | `Go` acknowledges the address before it jumps | `go` |
| AN 3.6 | the checksum of a write covers its length byte | `write memory` |
| AN 3.6 | nothing is programmed before the checksum is verified | `write memory` |
| AN 3.8 | the checksum of an erase covers the page count and every page number | `extended erase` |
| AN 3.8 | nothing is erased before the checksum is verified and every page is allowed | `extended erase` |

## Host tool

`upload.py <port> <image.elf>` is the supported way to use the loader. It takes the ELF file because that
says which processor and which addresses the image is for, which a raw binary does not. From step 3 on, any
step without the expected answer, or with an error of the port, starts over from step 2, a few times.

1. Check the file, and stop with the reason if anything does not fit, before the port is opened. It has to be a
   32-bit little-endian ELF executable for Arm with the board marker. The tool turns it into one block of bytes,
   from 0x08002000 to the last byte that a load segment stores in the file, by physical address, and on to the
   next multiple of 8. Whatever no segment stores is 0xFF. A segment without stored bytes, as for `.bss` and the
   heap, adds nothing. Stored bytes outside the image area are refused, which includes an image for the ordinary
   board target at 0x08000000. The vectors in the block have to pass the check of the loader, and the reset
   vector has to point at bytes stored by an executable segment. All following steps work on this block and
   nothing else.
2. Nothing else may drive PB7. Open the port at 8E1, and set its read timeout only once: on Windows, pyserial sets up
   the whole port again when it changes, and the USB serial chip garbles what it receives meanwhile. Reset the
   chip with a pulse on DTR.
3. Discard what was received, send 0x7F, wait up to 100 ms for the ACK, and repeat. The ACK counts only if it is the only
   byte received since that 0x7F, because the text an image sends can contain the same byte. After 1 s without an
   ACK go back to step 2. After the third time tell the person, who may press RST, and go on until they stop the
   tool. Over a connection that always takes longer than 100 ms for an answer, such as a slow network, this fails.
4. Get ID, and compare the whole answer. Then erase every page of the image area, with a timeout of 10 s.
   Nothing is read before this.
5. Write the block from its byte 256 on, 256 bytes at a time and the rest at the end, read it back and compare. Then do the
   same with the first 256 bytes, which hold the vectors.
6. `Go` to 0x08002000.

Of the other tools for this protocol, stm32flash works with `-S 0x08002000 -g 0x08002000`, once it knows the chip,
which its release 0.7 does not yet. It checks neither the board nor the vectors, and it writes the vectors first, so
an upload that is cut off can leave a part of an image that starts. stm32loader does not work: it reads the version
of ST's bootloader from the system memory, which this loader refuses.

## Prior art

- [CH32V203 UF2 loader](ch32v203-uf2-loader.md): a resident loader in the same place and of the same size, with
  the image linked behind it. There an image has to serve a watchdog and hand over by a register, because a
  host cannot reset that chip. Here it can.
- The serial bootloaders of Arduino and Espressif boards: reset through a control line of the USB serial chip.
- ST's ROM bootloader: the protocol. This loader answers with the ROM's chip ID, and differs in refusing what
  lies outside the image area, in reading back what it wrote, and in listening for a limited time.

## Installation

Needs a debug probe on J13, once. The read protection has to be off ([README](../../port/stmicro/stm32/README.md)).
`install.cfg` does the rest in OpenOCD:

1. Stop if the loader or the image stores anything outside its own area, or nothing at the start of it, where the
   vectors belong. An image for the ordinary board target would replace the loader. Stop too if the chip is another one or has less than 256 KB of flash, is read
   protected, or has an area of code readout protection. Such an area is left from an earlier use, and only goes
   with a change from read protection level 1 to 0 while `PCROP_RDP` is set (RM 3.5.2).
2. Remove the write protection of an earlier installation.
3. Program the loader and verify it.
4. Program the option bytes with the chip halted right after a reset: write protection of pages 0 to 3, the second
   write protection area empty, a watchdog that starts by software (`IWDG_SW` set), boot from flash whatever the pin BOOT0 reads (`nSWBOOT0` clear, `nBOOT0`
   set). The script never writes the read protection level: level 2 cannot be undone.
5. Load the option bytes. Only then does the chip notice that its flash is no longer empty (RM 3.3.2). Until then
   it can start the ROM bootloader: RM 3.3.2 exempts the option to boot from flash, but RM Table 1 does not.
   Read them back and compare, and check that `EMPTY` in `FLASH_ACR` is clear.
6. Program a first image and verify it. If that fails, erase the page with its vectors, so that the loader does not
   start a part of it.

## Evidence

- Protocol and address limits, flash errors: host tests of `protocol.zig`.
- Time limits: `the listen window` and `time limits of a session` there, with a byte that is taken one tick before each limit, and one that waits when the
  limit is found, in each phase, with and without a valid image.
- Files for another board, processor or address are refused before the port is opened, and an image with a RAM
  segment without stored bytes is accepted. A gap of more than a page between two segments is erased and
  written, and the vectors come last: `test_upload.py`.
- Speeds, flash, jump, and replacing an image that hangs, panics, has turned its receiver off, resets itself all the
  time, has suspended the flash, or is in Stop, Standby or Shutdown: on the Wio-E5 Development Kit.
- Resets in small steps through the erase of the page with the vectors, and through the write of the vectors: there
  too. The loader always listened afterwards and could erase the page, and nothing damaged started.
- The state of the chip at the start of an image: its registers compared there with those at the reset.
- An installation that fails at the image, or that is broken off: there too.
