#ifndef VOLUME_H
#define VOLUME_H

#include <stdint.h>

// The root directory and the two files of the FAT16 volume usb.c synthesizes. Most
// of these parameters *cannot* be changed, as synthesize_block in usb.c assumes a
// particular layout.

#define VOLUME_INFO_UF2 "UF2 Bootloader v1.0.0\nModel: QT Py CH32V203\nBoard-ID: CH32V203G6-QTPy\n"
#define VOLUME_INDEX_HTM "<!doctype html>\n<html><body><script>location.replace(\"https://learn.adafruit.com/adafruit-qt-py-ch32v203\")</script></body></html>\n"

#define DIRENT_SIZE         32u
// The entries ROOT_DIR holds: the label and the two files. The rest of the 16-entry
// root directory reads as never used.
#define ROOT_DIR_USED       3u

extern const uint8_t ROOT_DIR[DIRENT_SIZE * ROOT_DIR_USED];
extern const uint8_t INFO_UF2[sizeof(VOLUME_INFO_UF2)];
extern const uint8_t INDEX_HTM[sizeof(VOLUME_INDEX_HTM)];

#endif
