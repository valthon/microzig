#include "volume.h"

const uint8_t INFO_UF2[sizeof(VOLUME_INFO_UF2)] __attribute__((aligned(2))) = VOLUME_INFO_UF2;
const uint8_t INDEX_HTM[sizeof(VOLUME_INDEX_HTM)] __attribute__((aligned(2))) = VOLUME_INDEX_HTM;

// FAT has no "unknown" date: day and month count from 1 (fatgen103, "Date and Time
// Formats"). FastFAT turns a date it cannot convert, such as 0, into time 0, the year
// 1601 (fastfat timesup.c, FatFatDateToNtTime), and cmd's dir then fails with "The
// parameter is incorrect." So every entry carries a fixed date, the same in every
// build: 2026-01-01, 00:00.
#define FAT_DATE(year, month, day)  ((((year) - 1980) << 9) | ((month) << 5) | (day))
#define LOADER_DATE                 FAT_DATE(2026, 1, 1)
#define DATE_BYTES                  (LOADER_DATE & 0xff), (LOADER_DATE >> 8)

// FAT16 root directory entries
const uint8_t ROOT_DIR[DIRENT_SIZE * ROOT_DIR_USED] __attribute__((aligned(2))) = {
    'Q', 'T', 'P', 'Y', '2', '0', '3', 'B', 'O', 'O', 'T',      // name
    0x08,                                                       // attributes (volume label)
    0x00, 0x00,                                                 // case flags, creation tenths
    0x00, 0x00, DATE_BYTES, DATE_BYTES,                         // creation time and date, access date
    0x00, 0x00,                                                 // start cluster, high word
    0x00, 0x00, DATE_BYTES,                                     // write time and date
    0x00, 0x00,                                                 // start cluster
    0x00, 0x00, 0x00, 0x00,                                     // file size

    'I', 'N', 'F', 'O', '_', 'U', 'F', '2', 'T', 'X', 'T',      // name
    0x01,                                                       // attributes (RO)
    0x00, 0x00,                                                 // case flags, creation tenths
    0x00, 0x00, DATE_BYTES, DATE_BYTES,                         // creation time and date, access date
    0x00, 0x00,                                                 // start cluster, high word
    0x00, 0x00, DATE_BYTES,                                     // write time and date
    0x02, 0x00,                                                 // start cluster
    (sizeof(INFO_UF2) - 1), (sizeof(INFO_UF2) - 1) >> 8, (sizeof(INFO_UF2) - 1) >> 16, (sizeof(INFO_UF2) - 1) >> 24,

    'I', 'N', 'D', 'E', 'X', ' ', ' ', ' ', 'H', 'T', 'M',      // name
    0x01,                                                       // attributes (RO)
    0x00, 0x00,                                                 // case flags, creation tenths
    0x00, 0x00, DATE_BYTES, DATE_BYTES,                         // creation time and date, access date
    0x00, 0x00,                                                 // start cluster, high word
    0x00, 0x00, DATE_BYTES,                                     // write time and date
    0x03, 0x00,                                                 // start cluster
    (sizeof(INDEX_HTM) - 1), (sizeof(INDEX_HTM) - 1) >> 8, (sizeof(INDEX_HTM) - 1) >> 16, (sizeof(INDEX_HTM) - 1) >> 24,
};
