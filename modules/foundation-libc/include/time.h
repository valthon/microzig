#ifndef _FOUNDATION_LIBC_TIME_H_
#define _FOUNDATION_LIBC_TIME_H_

typedef long time_t;

struct tm {
    int tm_sec, tm_min, tm_hour, tm_mday, tm_mon, tm_year, tm_wday, tm_yday, tm_isdst;
};

#endif
