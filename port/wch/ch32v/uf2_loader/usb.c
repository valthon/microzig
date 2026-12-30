// USB side of the loader: a polled USBD driver and a mass storage device with a
// synthesized FAT16 volume. Derived from wch-uf2, see README.md.

#include "flash.h"
#include "hardware.h"
#include "info.h"
#include "upload.h"

typedef struct USBD_descriptor {
    uint32_t addr_tx;
    uint32_t count_tx;
    uint32_t addr_rx;
    uint32_t count_rx;
} USBD_descriptor;

// USBD memory allocation:
// WARNING THIS IS A 16-bit MEMORY LMAO
// In other words, the memory contains 16-bit values spaced out into 32-bit words:
// xx yy 00 00 | zz ww 00 00 | aa bb 00 00 | ..
// This significantly complicates memory copying.
// Also, accessing past the end of USBD RAM will lock up the entire core
// to the point where debugging stops working. This can be triggered by an "x"
// command in GDB (so be careful).
// There are indeed 512 bytes of total USBD RAM, but they span 1024 bytes of
// address space (because the 00 00 doesn't count).
// (It feels like WCH grafted an old core for not-32-bit processors into
// these RISC-V parts...)
// +0x00
//      descriptors (two sets of two endpoints)
// +0x20
//      EP 0 OUT (8 bytes)
// +0x30
//      EP 0 IN (8 bytes)
// +0x40
//      EP 1 OUT (64 bytes)
// +0xc0
//      EP 1 IN (64 bytes)
// +0x140
//      unused

// Note that every buffer that needs to be sent over USB must be 16-bit aligned
// (in code flash).
// This is assumed by copying code (which will copy in 16-bit chunks).

// Device descriptor
const uint8_t USB_DEV_DESC[18] __attribute__((aligned(2))) = {
    18,             // bLength
    1,              // bDescriptorType
    0x00, 0x02,     // bcdUSB
    0,              // bDeviceClass
    0,              // bDeviceSubClass
    0,              // bDeviceProtocol
    8,              // bMaxPacketSize0
    0x55, 0xf0,     // idVendor
    0x00, 0x00,     // idProduct
    0x00, 0x00,     // bcdDevice
    1,              // iManufacturer
    2,              // iProduct
    3,              // iSerialNumber
    1,              // bNumConfigurations
};

const uint8_t USB_CONF_DESC[0x20] __attribute__((aligned(2))) = {
    // Configuration descriptor
    9,              // bLength
    2,              // bDescriptorType
    0x20, 0x00,     // wTotalLength
    1,              // bNumInterfaces
    1,              // bConfigurationValue
    0,              // iConfiguration
    0x80,           // bmAttributes
    50,             // bMaxPower, 100 mA: one unit load, which a bus-powered hub can supply

    // Interface descriptor
    9,              // bLength
    4,              // bDescriptorType
    0,              // bInterfaceNumber
    0,              // bAlternateSetting
    2,              // bNumEndpoints
    0x08,           // bInterfaceClass
    0x05,           // bInterfaceSubClass
    0x50,           // bInterfaceProtocol
    0,              // iInterface

    // EP1 IN endpoint descriptor
    7,              // bLength
    5,              // bDescriptorType
    0x81,           // bEndpointAddress
    2,              // bmAttributes
    0x40, 0x00,     // wMaxPacketSize
    0,              // bInterval

    // EP1 OUT endpoint descriptor
    7,              // bLength
    5,              // bDescriptorType
    0x01,           // bEndpointAddress
    2,              // bmAttributes
    0x40, 0x00,     // wMaxPacketSize
    0,              // bInterval
};

// Must be UTF-16, and the first character is a *manually-calculated* total length
// (combined with a 0x03 string descriptor type)
// Non-latin is allowed, but LANGID is hardcoded to be 0x0409 (English (United States))
// further down in the code.
#define STRING_HEADER(chars) (0x0300 | ((chars) * 2 + 2))
const uint16_t USB_MANUF[9] = {STRING_HEADER(8), 'M', 'i', 'c', 'r', 'o', 'Z', 'i', 'g'};
const uint16_t USB_PRODUCT[20] = {STRING_HEADER(19), 'Q', 'T', ' ', 'P', 'y', ' ', 'C', 'H', '3', '2', 'V', '2', '0', '3', ' ', 'B', 'o', 'o', 't'};
// Used for outputting serial number from electronic signature bytes
const uint8_t HEXLUT[16] = {'0','1','2','3','4','5','6','7','8','9','A','B','C','D','E','F'};

// SCSI INQUIRY standard response
const uint8_t INQUIRY_RESPONSE[36] __attribute__((aligned(2))) = {
    0x00,   // direct access block device
    0x80,   // RMB removable media
    // (if you don't set the RMB flag, macOS will show an orange drive
    // instead of a grey drive, contrary to expectations of flash drives)
    0x04,   // SPC-2
    0x02,   // fixed, response data format
    0x1F,   // additional length
    0x00,   // xxx mostly obsolete junk
    0x00,
    0x00,
    // Vendor
    'M', 'i', 'c', 'r', 'o', 'Z', 'i', 'g',
    // Product
    'Q', 'T', ' ', 'P', 'y', ' ', 'V', '2', '0', '3', ' ', 'B', 'o', 'o', 't', ' ',
    // Revision
    ' ', ' ', ' ', ' ',
};

// FAT16 boot sector
// Most of these parameters *cannot* be changed,
// as synthesize_block assumes a particular layout
const uint8_t BOOT_SECTOR[0x3e] __attribute__((aligned(2))) = {
    0xeb, 0x3c, 0x90,                           // jump (seems to be required for some OSes to auto-mount)
    'A', 'r', 'c', 'a', 'n', 'e', 'N', 'b',     // oem name
    0x00, 0x02,                                 // 512 bytes/sector
    0x01,                                       // 1 sector/cluster
    0x01, 0x00,                                 // 1 reserved sector
    0x01,                                       // 1 fat
    0x10, 0x00,                                 // 16 root dir entries
    0x00, 0x40,                                 // num sectors
    0xf8,                                       // media descriptor
    0x40, 0x00,                                 // 16384 sectors/clusters -> 64 FAT sectors
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,         // useless stuff
    0x80,                                       // "drive number"
    0x00,                                       // reserved
    0x29,                                       // magic
    0xde, 0xad, 0xbe, 0xef,                     // serial number
    'Q', 'T', 'P', 'Y', '2', '0', '3', 'B', 'O', 'O', 'T',      // volume label
    'F', 'A', 'T', '1', '6', ' ', ' ', ' ',     // fs type
    // note that the trailing 55 aa is generated in code
    // (seemingly also required for auto-mount on some OSes)
};

// The drive's text files. A file's size leaves out the NUL, and each array is padded to an even
// size: LLD starts the fill pattern again at each gap (loader.ld), so a gap after an array that
// ends on an odd address would not read as erased flash.
#define TEXT_SIZE(text)     (sizeof(text) - 1)
#define EVEN_SIZE(text)     ((sizeof(text) + 1) / 2 * 2)
#define INFO_UF2_TEXT       "UF2 Bootloader " INFO_VERSION_TEXT "\nModel: QT Py CH32V203\nBoard-ID: " INFO_BOARD_ID "\n"
#define INDEX_HTM_TEXT      "<!doctype html>\n<html><body><script>location.replace(\"https://learn.adafruit.com/adafruit-qt-py-ch32v203\")</script></body></html>\n"

const uint8_t INFO_UF2[EVEN_SIZE(INFO_UF2_TEXT)] __attribute__((aligned(2))) = INFO_UF2_TEXT;
const uint8_t INDEX_HTM[EVEN_SIZE(INDEX_HTM_TEXT)] __attribute__((aligned(2))) = INDEX_HTM_TEXT;

// loader.ld places it in the last 32 bytes of the loader, where the updater reads it.
__attribute__((section(".info"), used)) const struct loader_info LOADER_INFO = {
    .magic = INFO_MAGIC,
    .layout = INFO_LAYOUT,
    .version = INFO_VERSION,
    .board_id = INFO_BOARD_ID,
    .reserved = INFO_RESERVED,
};

// FAT16 root directory entries
// Most of these parameters *cannot* be changed,
// as synthesize_block assumes a particular layout
const uint8_t ROOT_DIR[32 * 3] __attribute__((aligned(2))) = {
    'Q', 'T', 'P', 'Y', '2', '0', '3', 'B', 'O', 'O', 'T',      // name
    0x08,                                                       // attributes (volume label)
    0x00, 0x00,                                                 // reserved
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00,                         // timestamps
    0x00, 0x00,                                                 // reserved
    0x00, 0x00, 0x00, 0x00,                                     // timestamps
    0x00, 0x00,                                                 // start cluster
    0x00, 0x00, 0x00, 0x00,                                     // file size

    'I', 'N', 'F', 'O', '_', 'U', 'F', '2', 'T', 'X', 'T',      // name
    0x01,                                                       // attributes (RO)
    0x00, 0x00,                                                 // reserved
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00,                         // timestamps
    0x00, 0x00,                                                 // reserved
    0x00, 0x00, 0x00, 0x00,                                     // timestamps
    0x02, 0x00,                                                 // start cluster
    TEXT_SIZE(INFO_UF2_TEXT), TEXT_SIZE(INFO_UF2_TEXT) >> 8, TEXT_SIZE(INFO_UF2_TEXT) >> 16, TEXT_SIZE(INFO_UF2_TEXT) >> 24,

    'I', 'N', 'D', 'E', 'X', ' ', ' ', ' ', 'H', 'T', 'M',      // name
    0x01,                                                       // attributes (RO)
    0x00, 0x00,                                                 // reserved
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00,                         // timestamps
    0x00, 0x00,                                                 // reserved
    0x00, 0x00, 0x00, 0x00,                                     // timestamps
    0x03, 0x00,                                                 // start cluster
    TEXT_SIZE(INDEX_HTM_TEXT), TEXT_SIZE(INDEX_HTM_TEXT) >> 8, TEXT_SIZE(INDEX_HTM_TEXT) >> 16, TEXT_SIZE(INDEX_HTM_TEXT) >> 24,
};

#define ESIG_UNIID(x)       (*(volatile uint8_t*)(0x1FFFF7E8 + (x)))
// XXX manual claims 96 bits but only 64 bits seem to actually be programmed?

// Placed by loader.ld.
extern volatile USBD_descriptor     USB_DESCS[2];
extern volatile uint32_t            USB_EP0_OUT[4];
extern volatile uint32_t            USB_EP0_IN[4];
extern volatile uint32_t            USB_EP1_OUT[32];
extern volatile uint32_t            USB_EP1_IN[32];

struct state {
    // SCSI transfer in progress
    uint32_t cur_lba;
    uint32_t blocks_left;
    uint32_t csw_tag;
    uint32_t residue;
    // A bulk endpoint is stalled and the host still has to collect the status.
    bool csw_pending;
    bool write_failed;

    uint32_t active_config;
    uint32_t ctrl_state;
    uint32_t ctrl_x;
    uint32_t ctrl_size;
    const uint8_t *ctrl_desc;
    uint32_t msc_state;

    uint32_t ms;
    uint32_t last_tick;
    uint32_t last_host_ms;
    uint32_t complete_ms;

    uint32_t sector[SECTOR_WORDS];
    struct upload upload;
};
static struct state st;

// Constants for USBD registers
#define USB_EPTYPE_BULK     0b00
#define USB_EPTYPE_CONTROL  0b01

#define USB_STAT_DISABLED   0b00
#define USB_STAT_STALL      0b01
#define USB_STAT_NAK        0b10
#define USB_STAT_ACK        0b11

// XXX wrong access size, but this doesn't seem to matter
extern volatile uint32_t R16_USBD_EPR[16];
extern volatile uint16_t R16_USBD_CNTR;
extern volatile uint16_t R16_USBD_ISTR;
extern volatile uint16_t R16_USBD_DADDR;

// The loader feeds its watchdog for this long after the host's last request.
#define HOST_LIMIT_MS       (10 * 60 * 1000)
// The host collects the final status at once, or never.
#define COLLECT_LIMIT_MS    1000
// The pull-up stays off this long, as the USBD driver in src/hals does it. A host needs
// 2 ms at most to see the disconnect (USB 2.0 Table 7-13, TDDIS).
#define DETACH_MS           20u

// Everything in this code is controlled by various state machines

// USB device stack control transfer state handling
// state_x[7:0] = addr
#define STATE_SET_ADDR          0x00
// state_x[15:8] = byte pos
// state_x[7:0] = bytes left
#define STATE_GET_DESC          0x01
#define STATE_GET_STR_SERIAL    0x02
#define STATE_CTRL_SIMPLE_IN    0x03
// Zero-length status packet of a request without data
#define STATE_CTRL_SIMPLE_OUT   0x04

// USB MSC state handling
// st.msc_state contains both the state *and* request sense:
//  state[31:24] = additional sense code
//  state[23:20] = sense key
//  state[7:0] = state
#define STATE_WANT_CBW          0x00
#define STATE_SENT_CSW          0x01
#define STATE_SENT_CSW_REBOOT   0x02
#define STATE_SENT_DATA_IN      0x03
//  state[10:8] = sector fragment
#define STATE_SEND_MORE_READ    0x04
//  state[10:8] = sector fragment
#define STATE_WAITING_FOR_WRITE 0x05

#define EP_CTR_RX       (1 << 15)
#define EP_CTR_TX       (1 << 7)
#define EP_STATUS_OUT   (1 << 8)
#define DTOG_RX     (1 << 14)
#define DTOG_TX     (1 << 6)

__attribute__((always_inline)) static inline void set_ep_mode(uint32_t epidx, uint32_t epaddr, uint32_t eptype, uint32_t stat_rx, uint32_t stat_tx, uint32_t xtra, uint32_t clear_dtog) {
    // The way the shifts are written has been tweaked
    // to generate smaller code than some possible alternatives.
    // "xtra" sets EP_STATUS_OUT, or EP_CTR_RX to leave that flag alone:
    // the write clears both transfer flags otherwise.
    // EP_STATUS_OUT is an optimization present in the core to simplify
    // CONTROL IN transactions, i.e.:
    // 1. SETUP (H->D)
    // 2. IN (D->H)
    // 3. ZLP OUT (H->D) for status signaling
    // The bit optimizes step 3 s.t. it is not necessary to
    // check that a ZLP specifically was received.
    uint32_t val = R16_USBD_EPR[epidx];
    // Status and data toggle bits flip where a 1 is written, so writing back
    // a set toggle bit clears it.
    uint32_t cur_stats = val & (0x3030 | clear_dtog);
    uint32_t want_stats = (stat_rx << 12) | (stat_tx) << 4;
    R16_USBD_EPR[epidx] = epaddr | (eptype << 9) | xtra | (cur_stats ^ want_stats);
}
// Outlining these functions saves code size
// `keep` in the functions below is EP_CTR_RX where the caller handles IN, so that a
// packet that has just arrived is not lost.

// The status packet of a request without a data stage.
static void set_ep0_ack_in(void) {
    set_ep_mode(0, 0, USB_EPTYPE_CONTROL, USB_STAT_NAK, USB_STAT_ACK, 0, 0);
}
// A data packet of a control read. The host's status packet is welcome at any time: it
// may follow the last data packet before this code has seen that one leave, and a host
// may end the data stage early, as after a first packet that is shorter than the
// endpoint size it assumed (USB 2.0 §8.5.3).
static void set_ep0_data_in(uint32_t keep) {
    set_ep_mode(0, 0, USB_EPTYPE_CONTROL, USB_STAT_ACK, USB_STAT_ACK, EP_STATUS_OUT | keep, 0);
}
// Waits for the status packet of a control read.
static void set_ep0_ack_out(void) {
    set_ep_mode(0, 0, USB_EPTYPE_CONTROL, USB_STAT_ACK, USB_STAT_STALL, EP_STATUS_OUT | EP_CTR_RX, 0);
}
// The next SETUP is accepted all the same.
static void set_ep0_stall(uint32_t keep) {
    set_ep_mode(0, 0, USB_EPTYPE_CONTROL, USB_STAT_STALL, USB_STAT_STALL, keep, 0);
}
// OUT answers NAK for the same reason: the next command may follow the status at once.
static void set_ep1_ack_in(void) {
    set_ep_mode(1, 1, USB_EPTYPE_BULK, USB_STAT_NAK, USB_STAT_ACK, 0, 0);
}
// IN answers NAK, not STALL: the host may ask for the data of a command
// before this code has read the command.
static void set_ep1_ack_out(void) {
    set_ep_mode(1, 1, USB_EPTYPE_BULK, USB_STAT_ACK, USB_STAT_NAK, 0, 0);
}

// Whatever is armed or waits to be handled stays.
static void restart_ep1_toggle(uint32_t dtog) {
    R16_USBD_EPR[1] = 1 | (USB_EPTYPE_BULK << 9) | EP_CTR_RX | EP_CTR_TX | (R16_USBD_EPR[1] & dtog);
}

__attribute__((always_inline)) static inline uint32_t min(uint32_t a, uint32_t b) {
    if (a <= b)
        return a;
    return b;
}

const uint8_t MODE_SENSE_6[4] __attribute__((aligned(2))) = {
    0x03, 0x00, 0x00, 0x00,
};
const uint8_t MODE_SENSE_10[8] __attribute__((aligned(2))) = {
    0x00, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};
const uint8_t READ_FORMAT_CAPACITY[12] __attribute__((aligned(2))) = {
    0x00, 0x00, 0x00,
    0x08,
    0x00, 0x00, 0x40, 0x00,     // 8 MiB
    0x02,                       // formatted media
    0x00, 0x02, 0x00,           // 512 bytes / sector
};
const uint8_t READ_CAPACITY[8] __attribute__((aligned(2))) = {
    0x00, 0x00, 0x3f, 0xff,     // 8 MiB
    0x00, 0x00, 0x02, 0x00,
};

static void synthesize_block(uint32_t block, uint32_t piece) {
    if (block == 0 || block == 65 || block == 66 || block == 67) {
        const uint16_t *sector_ptr;
        uint32_t sector_sz_16bits;
        if (block == 0) {
            sector_ptr = (uint16_t*)BOOT_SECTOR;
            sector_sz_16bits = (sizeof(BOOT_SECTOR) + 1) / 2;
        } else if (block == 65) {
            sector_ptr = (uint16_t*)ROOT_DIR;
            sector_sz_16bits = (sizeof(ROOT_DIR) + 1) / 2;
        } else if (block == 66) {
            sector_ptr = (uint16_t*)INFO_UF2;
            sector_sz_16bits = (TEXT_SIZE(INFO_UF2_TEXT) + 1) / 2;
        } else if (block == 67) {
            sector_ptr = (uint16_t*)INDEX_HTM;
            sector_sz_16bits = (TEXT_SIZE(INDEX_HTM_TEXT) + 1) / 2;
        }

        uint32_t cur_offset_16bits = piece * 32;

        uint32_t usbofs, secofs;
        for (usbofs = 0, secofs = cur_offset_16bits; usbofs < 32 && secofs < sector_sz_16bits; usbofs++, secofs++)
            USB_EP1_IN[usbofs] = sector_ptr[secofs];
        for (; usbofs < 32; usbofs++)
            USB_EP1_IN[usbofs] = 0;

        if (block == 0 && piece == 7)
            USB_EP1_IN[31] = 0xaa55;
    } else if (block == 1 && piece == 0) {
        // special FAT entries
        USB_EP1_IN[0] = 0xfff8;
        USB_EP1_IN[1] = 0xffff;
        // one cluster each for the UF2 files
        USB_EP1_IN[2] = 0xfff8;
        USB_EP1_IN[3] = 0xfff8;
        for (int i = 4; i < 32; i++)
            USB_EP1_IN[i] = 0;
    } else {
        for (int i = 0; i < 32; i++)
            USB_EP1_IN[i] = 0;
    }

    USB_DESCS[1].count_tx = 64;
    set_ep1_ack_in();
}

static void make_msc_csw(uint32_t dCSWTag, uint32_t error) {
    USB_EP1_IN[0] = 0x5355;
    USB_EP1_IN[1] = 0x5342;
    USB_EP1_IN[2] = dCSWTag;
    USB_EP1_IN[3] = dCSWTag >> 16;
    USB_EP1_IN[4] = st.residue;
    USB_EP1_IN[5] = st.residue >> 16;
    USB_EP1_IN[6] = error;
    USB_DESCS[1].count_tx = 13;
    st.csw_pending = false;
    set_ep1_ack_in();
}

// Answers a command with at most the bytes the host asked for (BOT §6.7.2).
static void send_data_in(const uint16_t *data, uint32_t len, uint32_t wanted) {
    if (wanted == 0) {
        make_msc_csw(st.csw_tag, 0);
        st.msc_state = STATE_SENT_CSW;
        return;
    }
    for (uint32_t i = 0; i < (len + 1) / 2; i++)
        USB_EP1_IN[i] = data[i];
    if (len > wanted)
        len = wanted;
    USB_DESCS[1].count_tx = len;
    st.residue = wanted - len;
    set_ep1_ack_in();
    st.msc_state = STATE_SENT_DATA_IN;
}

// Fail a command that may have a data phase. The host clears the halt it runs into
// and then collects the status.
static void fail_with_stall(uint32_t sense) {
    st.csw_pending = true;
    st.msc_state = STATE_SENT_CSW | sense;
    set_ep_mode(1, 1, USB_EPTYPE_BULK, USB_STAT_STALL, USB_STAT_STALL, 0, 0);
}

static void host_heard(void) {
    st.last_host_ms = st.ms;
    watchdog_feed();
}

static void update_time(void) {
    uint32_t now = R32_STK_CNTL;
    while (now - st.last_tick >= TICKS_PER_MS) {
        st.last_tick += TICKS_PER_MS;
        st.ms++;
    }
}

static void wait_ms(uint32_t ms) {
    uint32_t start = R32_STK_CNTL;
    while (R32_STK_CNTL - start < ms * TICKS_PER_MS) {}
}

// The loader runs at 96 MHz from here on.
const uint32_t flash_reset_kilopolls = FLASH_RESET_KILOPOLLS_LOADER;

__attribute__((noreturn)) static void leave(void) {
    // Let the host finish with the status it collected.
    wait_ms(50);
    R32_EXTEN_CTR &= ~EXTEN_USBDPU;
    R16_USBD_CNTR = 0b11;
    wait_ms(DETACH_MS);
    reset_with_request(REQUEST_NEW_IMAGE);
}

__attribute__((noreturn)) void usb_run(void) {
    // Nothing zeroes the loader's RAM, and an image keeps all of it until loader mode.
    flash_launched = false;
    // PLL setup: system clock 96 MHz
    R32_EXTEN_CTR |= (1 << 4);  // HSI to the PLL undivided
    R32_RCC_CFGR0 = (R32_RCC_CFGR0 & ~0xff0000) | (0b01101000 << 16);
    R32_RCC_CTLR |= (1 << 24);
    while (!(R32_RCC_CTLR & (1 << 25))) {}
    R32_RCC_CFGR0 = (R32_RCC_CFGR0 & ~0b11) | 0b10;
    while ((R32_RCC_CFGR0 & 0b1100) != 0b1000) {}

    // As recommended in the manual, output low on these pins before enabling USB
    R32_RCC_APB2PCENR |= (1 << 2);
    R32_GPIOA_CFGHR = (R32_GPIOA_CFGHR & ~(0xff << 12)) | (0b00100010 << 12);
    R32_GPIOA_BSHR = (1 << 27) | (1 << 28);

    // Enable USB
    R32_RCC_APB1PCENR |= (1 << 23);
    R16_USBD_CNTR = 1;
    USB_DESCS[0].addr_tx = 0x30 / 2;
    USB_DESCS[0].addr_rx = 0x20 / 2;
    USB_DESCS[0].count_rx = ((8 / 2) << 10);
    USB_DESCS[1].addr_tx = 0xc0 / 2;
    USB_DESCS[1].addr_rx = 0x40 / 2;
    USB_DESCS[1].count_rx = (1 << 10) | (1 << 15);
    // XXX because the table is at offset 0 don't bother writing this

    st.active_config = 0;
    st.ctrl_state = 0;
    st.ctrl_x = 0;
    st.ctrl_size = 0;
    st.ctrl_desc = 0;
    st.msc_state = STATE_WANT_CBW;
    st.csw_pending = false;
    st.write_failed = false;
    st.ms = 0;
    st.last_host_ms = 0;
    upload_init(&st.upload);
    R32_STK_CTLR = STK_RUN;
    st.last_tick = R32_STK_CNTL;

    // Attach USB. The image may have been attached until the reset.
    wait_ms(DETACH_MS);
    R16_USBD_CNTR = 0;
    R16_USBD_ISTR = 0;
    R32_EXTEN_CTR |= EXTEN_USBDPU;

    while (1) {
        update_time();
        if (st.active_config != 0 && st.ms - st.last_host_ms < HOST_LIMIT_MS)
            watchdog_feed();
        if (st.upload.complete && st.ms - st.complete_ms > COLLECT_LIMIT_MS)
            leave();

        uint32_t usb_int_status = R16_USBD_ISTR;
        if (usb_int_status & (1 << 10)) {
            // RESET
            R16_USBD_ISTR = (uint16_t)~(1 << 10);
            st.active_config = 0;
            st.msc_state = STATE_WANT_CBW;
            st.csw_pending = false;
            host_heard();
            // set all to STALL, SETUP will come in nonetheless
            set_ep0_stall(0);
            set_ep_mode(1, 1, USB_EPTYPE_BULK, USB_STAT_DISABLED, USB_STAT_DISABLED, 0, 0);
            R16_USBD_DADDR = 0x80;
            R16_USBD_CNTR = 0;
        } else if (usb_int_status & (1 << 11)) {
            // suspend
            R16_USBD_ISTR = (uint16_t)~(1 << 11);
            // FIXME: note that this polling code makes the core exceed
            // suspend current limits
            // (the "Suspend Current Limit Changes ECN" says that 2.5 mA is allowed, but
            // the CH32V203 datasheet says that supply current in run mode is somewhere
            // between 3.7 mA to 7.1 mA at a F_{HCLK} of 96 MHz. Ports are usually not
            // sensitive to this, it merely breaks the rules and wastes battery life.)
            R16_USBD_CNTR |= 1 << 3;
            R16_USBD_CNTR |= 1 << 2;
        } else if (usb_int_status & (1 << 12)) {
            // wakeup
            R16_USBD_ISTR = (uint16_t)~(1 << 12);
            R16_USBD_CNTR = 0;
        } else if (usb_int_status & (1 << 15)) {
            uint32_t epidx = usb_int_status & 0xf;
            uint32_t ep_status = R16_USBD_EPR[epidx];
            if ((ep_status & (1 << 15)) && (epidx == 0)) {
                if (ep_status & (1 << 11)) {
                    // setup, STAT_RX and STAT_TX both now NAK
                    uint16_t bRequest_bmRequestType = USB_EP0_OUT[0];
                    uint32_t wLength = USB_EP0_OUT[3];
                    // ctrl_x keeps the length in 8 bits. No descriptor is longer.
                    if (wLength > 255) wLength = 255;
                    host_heard();
                    if (bRequest_bmRequestType == 0x0080 || bRequest_bmRequestType == 0x0081 || bRequest_bmRequestType == 0x0082) {
                        // GET_STATUS. A failed command halts both bulk endpoints.
                        USB_EP0_IN[0] = bRequest_bmRequestType == 0x0082 && (USB_EP0_OUT[2] & 0xf) == 1 && st.csw_pending;
                        USB_DESCS[0].count_tx = min(2, wLength);
                        st.ctrl_state = STATE_CTRL_SIMPLE_IN;
                        set_ep0_data_in(0);
                    } else if (bRequest_bmRequestType == 0x0102) {
                        // CLEAR_FEATURE
                        // ENDPOINT_HALT restarts the data toggle (USB 2.0 §9.4.5).
                        uint32_t wIndex = USB_EP0_OUT[2];
                        if (wIndex == 0x81) {
                            if (st.csw_pending) {
                                set_ep_mode(1, 1, USB_EPTYPE_BULK, USB_STAT_NAK, USB_STAT_NAK, 0, DTOG_TX);
                                make_msc_csw(st.csw_tag, 1);
                            } else {
                                restart_ep1_toggle(DTOG_TX);
                            }
                            USB_DESCS[0].count_tx = 0;
                            st.ctrl_state = STATE_CTRL_SIMPLE_OUT;
                            set_ep0_ack_in();
                        } else if (wIndex == 0x01) {
                            if (st.csw_pending) {
                                set_ep_mode(1, 1, USB_EPTYPE_BULK, USB_STAT_NAK, USB_STAT_NAK, 0, DTOG_RX);
                                make_msc_csw(st.csw_tag, 1);
                            } else {
                                restart_ep1_toggle(DTOG_RX);
                            }
                            USB_DESCS[0].count_tx = 0;
                            st.ctrl_state = STATE_CTRL_SIMPLE_OUT;
                            set_ep0_ack_in();
                        } else {
                            set_ep0_stall(0);
                        }
                    } else if (bRequest_bmRequestType == 0xFF21) {
                        // Bulk-Only Mass Storage Reset. The host clears both halts next.
                        st.msc_state = STATE_WANT_CBW;
                        st.csw_pending = false;
                        set_ep_mode(1, 1, USB_EPTYPE_BULK, USB_STAT_ACK, USB_STAT_NAK, 0, 0);
                        USB_DESCS[0].count_tx = 0;
                        st.ctrl_state = STATE_CTRL_SIMPLE_OUT;
                        set_ep0_ack_in();
                    } else if (bRequest_bmRequestType == 0xFEA1) {
                        // Get Max LUN
                        USB_EP0_IN[0] = 0;
                        USB_DESCS[0].count_tx = min(1, wLength);
                        st.ctrl_state = STATE_CTRL_SIMPLE_IN;
                        set_ep0_data_in(0);
                    } else if (bRequest_bmRequestType == 0x0500) {
                        // SET_ADDRESS
                        st.ctrl_x = USB_EP0_OUT[1];
                        st.ctrl_state = STATE_SET_ADDR;
                        USB_DESCS[0].count_tx = 0;
                        set_ep0_ack_in();
                    } else if (bRequest_bmRequestType == 0x0680) {
                        // GET_DESCRIPTOR
                        uint32_t wValue = USB_EP0_OUT[1];
                        if (wValue == 0x0100 || wValue == 0x0200 || wValue == 0x0301 || wValue == 0x0302) {
                            if (wValue == 0x0100) {
                                st.ctrl_desc = USB_DEV_DESC;
                                st.ctrl_size = sizeof(USB_DEV_DESC);
                            } else if (wValue == 0x0200) {
                                st.ctrl_desc = USB_CONF_DESC;
                                st.ctrl_size = sizeof(USB_CONF_DESC);
                            } else if (wValue == 0x0301) {
                                st.ctrl_desc = (uint8_t*)USB_MANUF;
                                st.ctrl_size = sizeof(USB_MANUF);
                            } else if (wValue == 0x0302) {
                                st.ctrl_desc = (uint8_t*)USB_PRODUCT;
                                st.ctrl_size = sizeof(USB_PRODUCT);
                            }

                            for (int i = 0; i < 8; i+=2)
                                USB_EP0_IN[i / 2] = *((uint16_t*)(st.ctrl_desc + i));
                            if (wLength < 8) {
                                USB_DESCS[0].count_tx = wLength;
                                st.ctrl_x = 0;
                                st.ctrl_state = STATE_GET_DESC;
                            } else {
                                USB_DESCS[0].count_tx = 8;
                                st.ctrl_x = (8 << 8) | (wLength - 8);
                                st.ctrl_state = STATE_GET_DESC;
                            }
                            set_ep0_data_in(0);
                        } else if (wValue == 0x0300) {
                            // string LANGIDs
                            USB_EP0_IN[0] = 0x0304;
                            USB_EP0_IN[1] = 0x0409;
                            USB_DESCS[0].count_tx = min(4, wLength);
                            st.ctrl_state = STATE_CTRL_SIMPLE_IN;
                            set_ep0_data_in(0);
                        } else if (wValue == 0x0303) {
                            // Note: having a serial number is mandatory for USB MSC
                            // (and is generally nice to have)
                            USB_EP0_IN[0] = 0x0300 | (24 * 2 + 2);
                            USB_EP0_IN[1] = HEXLUT[ESIG_UNIID(0) >> 4];
                            USB_EP0_IN[2] = HEXLUT[ESIG_UNIID(0) & 0xf];
                            USB_EP0_IN[3] = HEXLUT[ESIG_UNIID(1) >> 4];
                            if (wLength < 8) {
                                USB_DESCS[0].count_tx = wLength;
                                st.ctrl_x = 0;
                                st.ctrl_state = STATE_GET_STR_SERIAL;
                            } else {
                                USB_DESCS[0].count_tx = 8;
                                st.ctrl_x = (8 << 8) | (wLength - 8);
                                st.ctrl_state = STATE_GET_STR_SERIAL;
                            }
                            set_ep0_data_in(0);
                        } else {
                            // bad descriptor
                            set_ep0_stall(0);
                        }
                    } else if (bRequest_bmRequestType == 0x0880) {
                        // GET_CONFIGURATION
                        USB_EP0_IN[0] = st.active_config;
                        USB_DESCS[0].count_tx = min(1, wLength);
                        st.ctrl_state = STATE_CTRL_SIMPLE_IN;
                        set_ep0_data_in(0);
                    } else if (bRequest_bmRequestType == 0x0900) {
                        // SET_CONFIGURATION
                        uint32_t wValue = USB_EP0_OUT[1];
                        if (wValue == 0 || wValue == 1) {
                            st.active_config = wValue;
                            if (wValue) {
                                // activate, allow OUT
                                set_ep_mode(1, 1, USB_EPTYPE_BULK, USB_STAT_ACK, USB_STAT_NAK, 0, DTOG_RX | DTOG_TX);
                                st.msc_state = STATE_WANT_CBW;
                            } else {
                                // deactivate
                                set_ep_mode(1, 1, USB_EPTYPE_BULK, USB_STAT_DISABLED, USB_STAT_DISABLED, 0, 0);
                            }
                            st.csw_pending = false;
                            USB_DESCS[0].count_tx = 0;
                            st.ctrl_state = STATE_CTRL_SIMPLE_OUT;
                            set_ep0_ack_in();
                        } else {
                            set_ep0_stall(0);
                        }
                    } else if (bRequest_bmRequestType == 0x0A81) {
                        // GET_INTERFACE
                        USB_EP0_IN[0] = 0;
                        USB_DESCS[0].count_tx = min(1, wLength);
                        st.ctrl_state = STATE_CTRL_SIMPLE_IN;
                        set_ep0_data_in(0);
                    } else {
                        // unknown
                        set_ep0_stall(0);
                    }
                } else {
                    // back to stall for everything, expect SETUP
                    set_ep0_stall(0);
                }
            } else if ((ep_status & (1 << 7)) && (epidx == 0)) {
                switch (st.ctrl_state) {
                    case STATE_SET_ADDR:
                        R16_USBD_DADDR = 0x80 | (st.ctrl_x & 0x7f);
                        // back to stall for everything, expect SETUP
                        set_ep0_stall(EP_CTR_RX);
                        break;
                    case STATE_CTRL_SIMPLE_OUT:
                        set_ep0_stall(EP_CTR_RX);
                        break;
                    case STATE_GET_DESC:
                    case STATE_GET_STR_SERIAL:
                        {
                            uint32_t x = st.ctrl_x;
                            uint32_t byte_pos = (x >> 8) & 0xff;
                            uint32_t bytes_left = x & 0xff;
                            if (bytes_left == 0) {
                                set_ep0_ack_out();
                            } else {
                                uint32_t bytes = bytes_left;
                                if (bytes > 8) bytes = 8;
                                if (st.ctrl_state == STATE_GET_DESC) {
                                    if (byte_pos + bytes > st.ctrl_size)
                                        bytes = st.ctrl_size - byte_pos;
                                    for (uint32_t i = 0; i < bytes; i += 2)
                                        USB_EP0_IN[i / 2] = *((uint16_t*)(st.ctrl_desc + byte_pos + i));
                                } else {
                                    uint32_t serial_no_pos = (byte_pos - 2) / 2;
                                    uint32_t ascii_bytes = (bytes + 1) / 2;
                                    if (serial_no_pos + ascii_bytes > 24) {
                                        ascii_bytes = 24 - serial_no_pos;
                                        // xxx this should be fine, reads 8 byte chunks
                                        bytes = ascii_bytes * 2;
                                    }
                                    for (uint32_t i = 0; i < ascii_bytes; i++)
                                        USB_EP0_IN[i] = HEXLUT[(ESIG_UNIID((serial_no_pos + i) / 2) >> ((1 - ((serial_no_pos + i) % 2)) * 4)) & 0xf];
                                }
                                if (bytes < 8) {
                                    USB_DESCS[0].count_tx = bytes;
                                    st.ctrl_x = 0;
                                } else {
                                    USB_DESCS[0].count_tx = 8;
                                    st.ctrl_x = ((byte_pos + 8) << 8) | (bytes_left - 8);
                                }
                                set_ep0_data_in(EP_CTR_RX);
                            }
                        }
                        break;
                    case STATE_CTRL_SIMPLE_IN:
                        set_ep0_ack_out();
                        break;
                }
            } else if ((ep_status & (1 << 15)) && (epidx == 1)) {
                // ep 1 out
                switch (st.msc_state & 0xff) {
                    case STATE_WANT_CBW:
                        if ((USB_DESCS[1].count_rx & 0x3f) != 0x1f || USB_EP1_OUT[0] != 0x5355 || USB_EP1_OUT[1] != 0x4342) {
                            set_ep1_ack_out();
                        } else {
                            host_heard();
                            uint32_t dCSWTag = USB_EP1_OUT[2] | (USB_EP1_OUT[3] << 16);
                            st.csw_tag = dCSWTag;
                            uint32_t dCBWDataTransferLength = USB_EP1_OUT[4] | (USB_EP1_OUT[5] << 16);
                            // until data moves
                            st.residue = dCBWDataTransferLength;
                            uint32_t operation_code = USB_EP1_OUT[7] >> 8;

                            switch (operation_code) {
                                case 0x00:
                                    // test unit ready
                                    make_msc_csw(dCSWTag, 0);
                                    st.msc_state = STATE_SENT_CSW;
                                    break;
                                case 0x03: {
                                    // request sense
                                    // fixed format, 10 bytes after the first 8
                                    uint16_t sense[9];
                                    for (uint32_t i = 0; i < 9; i++)
                                        sense[i] = 0;
                                    sense[0] = 0x0070;
                                    sense[1] = (st.msc_state >> 20) & 0xf;
                                    sense[3] = 10 << 8;
                                    sense[6] = (st.msc_state >> 24) & 0xff;
                                    send_data_in(sense, sizeof(sense), dCBWDataTransferLength);
                                    break;
                                }
                                case 0x12:
                                    // inquiry
                                    if (USB_EP1_OUT[8] == 0) {
                                        send_data_in((uint16_t*)INQUIRY_RESPONSE, sizeof(INQUIRY_RESPONSE), dCBWDataTransferLength);
                                        break;
                                    }
                                    fail_with_stall((5 << 20) | (0x24 << 24));
                                    break;
                                case 0x1a:
                                    // mode sense (6)
                                    send_data_in((uint16_t*)MODE_SENSE_6, sizeof(MODE_SENSE_6), dCBWDataTransferLength);
                                    break;
                                case 0x1b: {
                                    // start/stop unit
                                    uint32_t param = USB_EP1_OUT[9] >> 8;
                                    make_msc_csw(dCSWTag, 0);
                                    // this flag is used by "eject" in Windows Explorer
                                    // (*not* safely remove hardware though,
                                    // and also not "drag to trash" in macOS)
                                    if (param == 0x02)
                                        st.msc_state = STATE_SENT_CSW_REBOOT;
                                    else
                                        st.msc_state = STATE_SENT_CSW;
                                    break;
                                }
                                case 0x23:
                                    // read format capacity
                                    // without this command, Windows won't detect the drive
                                    // (but Linux and macOS will)
                                    send_data_in((uint16_t*)READ_FORMAT_CAPACITY, sizeof(READ_FORMAT_CAPACITY), dCBWDataTransferLength);
                                    break;
                                case 0x5a:
                                    // mode sense (10)
                                    send_data_in((uint16_t*)MODE_SENSE_10, sizeof(MODE_SENSE_10), dCBWDataTransferLength);
                                    break;
                                case 0x25:
                                    // READ CAPACITY (10)
                                    // xxx don't bother checking the silly fields
                                    send_data_in((uint16_t*)READ_CAPACITY, sizeof(READ_CAPACITY), dCBWDataTransferLength);
                                    break;
                                case 0x28:
                                case 0x2a:
                                    {
                                        // READ (10) / WRITE (10)
                                        // xxx also don't bother checking the flags
                                        // @ 16: flags lba3
                                        // @ 18: lba2 lba1
                                        // @ 20: lba0 group
                                        // @ 22: len1 len0
                                        uint32_t lba = (USB_EP1_OUT[8] << 16) & 0xff000000;
                                        uint32_t tmp = USB_EP1_OUT[9];
                                        lba |= (tmp & 0xff) << 16;
                                        lba |= (tmp & 0xff00);
                                        tmp = USB_EP1_OUT[10];
                                        lba |= (tmp & 0xff);
                                        tmp = USB_EP1_OUT[11];
                                        uint32_t blocks = (tmp >> 8) | ((tmp & 0xff) << 8);

                                        // The following checks are out of paranoia
                                        // Hosts don't seem to send this crap
                                        if (blocks > 0x4000 || lba >= 0x4000 || (blocks + lba) > 0x4000 || dCBWDataTransferLength != blocks * 512) {
                                            fail_with_stall((5 << 20) | (0x24 << 24));
                                            break;
                                        }

                                        if (blocks == 0) {
                                            make_msc_csw(dCSWTag, 0);
                                            st.msc_state = STATE_SENT_CSW;
                                            break;
                                        }

                                        st.blocks_left = blocks;
                                        st.residue = 0;

                                        if (operation_code == 0x28) {
                                            // READ
                                            st.cur_lba = lba;
                                            synthesize_block(lba, 0);
                                            st.msc_state = STATE_SEND_MORE_READ;
                                        } else {
                                            // WRITE
                                            // Note: bug that took forever to track down: need to set up IN
                                            // for *NAK* and *not* STALL.
                                            // Hosts seem to do the BULK IN asynchronously with sending all of the
                                            // data on the BULK OUT pipe (which takes multiple USB packets to send).
                                            // If the BULK IN (asynchronously) returns STALL,
                                            // the host will assume the command failed rather than "not done yet".
                                            // This will trigger mysterious bugs:
                                            // * Linux will fail using dd oflag=direct or with too much data written,
                                            // but you will win the race condition for small transfers.
                                            // * Windows will take a long time to detect and will only work
                                            // a fraction of the time (USBPcap shows a large number of device resets)
                                            set_ep_mode(1, 1, USB_EPTYPE_BULK, USB_STAT_ACK, USB_STAT_NAK, 0, 0);
                                            st.msc_state = STATE_WAITING_FOR_WRITE;
                                            st.write_failed = false;
                                        }
                                        break;
                                    }
                                default:
                                    // illegal command
                                    st.msc_state = STATE_SENT_CSW | (5 << 20);
                                    // Not checking the transfer length here will trigger mysterious bugs,
                                    // especially on Windows. Windows will get upset when trying to read
                                    // the *SCSI* serial number page using INQUIRY.
                                    // Quirks that happen when trying to do data transfer and control plane ops
                                    // via the same pipe...
                                    if (dCBWDataTransferLength == 0) {
                                        make_msc_csw(dCSWTag, 1);
                                    } else {
                                        fail_with_stall(5 << 20);
                                    }
                                    break;
                            }
                        }
                        break;
                    case STATE_WAITING_FOR_WRITE: {
                        uint32_t piece = (st.msc_state >> 8) & 0b111;
                        for (int i = 0; i < 16; i++)
                            st.sector[piece * 16 + i] = (USB_EP1_OUT[i * 2] & 0xffff) | (USB_EP1_OUT[i * 2 + 1] << 16);

                        if (piece != 7) {
                            set_ep_mode(1, 1, USB_EPTYPE_BULK, USB_STAT_ACK, USB_STAT_NAK, 0, 0);
                            st.msc_state += 0x100;
                            break;
                        }

                        // full sector is done
                        host_heard();
                        if (upload_sector(&st.upload, st.sector, st.ms) != UPLOAD_OK)
                            st.write_failed = true;
                        st.complete_ms = st.ms;

                        if (st.blocks_left != 1) {
                            st.blocks_left--;
                            set_ep_mode(1, 1, USB_EPTYPE_BULK, USB_STAT_ACK, USB_STAT_NAK, 0, 0);
                            st.msc_state = STATE_WAITING_FOR_WRITE;
                        } else if (st.write_failed) {
                            make_msc_csw(st.csw_tag, 1);
                            // medium error, write error
                            st.msc_state = STATE_SENT_CSW | (3 << 20) | (0x0c << 24);
                        } else {
                            make_msc_csw(st.csw_tag, 0);
                            st.msc_state = st.upload.complete ? STATE_SENT_CSW_REBOOT : STATE_SENT_CSW;
                        }
                        break;
                    }
                }
            } else if ((ep_status & (1 << 7)) && (epidx == 1)) {
                // ep 1 in
                uint32_t dCSWTag = st.csw_tag;
                switch (st.msc_state & 0xff) {
                    case STATE_SENT_CSW:
                        set_ep1_ack_out();
                        st.msc_state = (st.msc_state & 0xffffff00) | STATE_WANT_CBW;
                        break;
                    case STATE_SENT_CSW_REBOOT:
                        leave();
                    case STATE_SENT_DATA_IN:
                        make_msc_csw(dCSWTag, 0);
                        st.msc_state = STATE_SENT_CSW;
                        break;
                    case STATE_SEND_MORE_READ: {
                        uint32_t piece = (st.msc_state >> 8) & 0b111;
                        if (piece != 7) {
                            synthesize_block(st.cur_lba, piece + 1);
                            st.msc_state += 0x100;
                        } else {
                            if (st.blocks_left == 1) {
                                make_msc_csw(dCSWTag, 0);
                                st.msc_state = STATE_SENT_CSW;
                            } else {
                                synthesize_block(st.cur_lba + 1, 0);
                                st.cur_lba++;
                                st.blocks_left--;
                                st.msc_state = STATE_SEND_MORE_READ;
                            }
                        }
                        break;
                    }
                }
            }
        }
    }
}
