//! This allows manipulation of dates and times.
//!
//! Notes:
//! - Date operations are based on the Gregorian calendar, so dates and times
//!   prior to 15 October 1582 may not be accurate.
//! - No support for BCE dates.

pub const std = @import("std");
pub const time = @import("../root.zig").time;

const DateTime = @This();

year: u16,
month: u4,
day: u5,
hour: u5,
minute: u6,
second: u6,
millisecond: u10,
timezone: Timezone = .UTC,

/// Days of the week
pub const DayOfWeek = enum(u3) {
    Sunday,
    Monday,
    Tuesday,
    Wednesday,
    Thursday,
    Friday,
    Saturday,
};

pub const Error = error{
    InvalidYear,
    InvalidMonth,
    InvalidDay,
    InvalidHour,
    InvalidMinute,
    InvalidSecond,
    InvalidMillisecond,
    InvalidTimezone,
    InvalidOffset,
    NotEnoughSpace,
    InvalidFormat,
};

/// A date order
pub const DateOrder = enum(u2) {
    ymd,
    mdy,
    dmy,
};

/// Datetime to string localization
pub const Localization = struct {
    day_names: [7][]const u8,
    day_abbr: [7][]const u8,
    month_names: [12][]const u8,
    month_abbr: [12][]const u8,
    am_pm: [2][]const u8,

    // English
    pub const en: Localization = .{
        .day_names = .{
            "Sunday",
            "Monday",
            "Tuesday",
            "Wednesday",
            "Thursday",
            "Friday",
            "Saturday",
        },
        .day_abbr = .{
            "Sun",
            "Mon",
            "Tue",
            "Wed",
            "Thu",
            "Fri",
            "Sat",
        },
        .month_names = .{
            "January",
            "February",
            "March",
            "April",
            "May",
            "June",
            "July",
            "August",
            "September",
            "October",
            "November",
            "December",
        },
        .month_abbr = .{
            "Jan",
            "Feb",
            "Mar",
            "Apr",
            "May",
            "Jun",
            "Jul",
            "Aug",
            "Sep",
            "Oct",
            "Nov",
            "Dec",
        },
        .am_pm = .{
            "AM",
            "PM",
        },
    };

    // Deutsch
    pub const de: Localization = .{
        .day_names = .{
            "Sonntag",
            "Montag",
            "Dienstag",
            "Mittwoch",
            "Donnerstag",
            "Freitag",
            "Samstag",
        },
        .day_abbr = .{
            "Son",
            "Mon",
            "Die",
            "Mit",
            "Don",
            "Fre",
            "Sam",
        },
        .month_names = .{
            "Januar",
            "Februar",
            "März",
            "April",
            "Mai",
            "Juni",
            "Juli",
            "August",
            "September",
            "Oktober",
            "November",
            "Dezember",
        },
        .month_abbr = .{
            "Jan",
            "Feb",
            "Mar",
            "Apr",
            "Mai",
            "Jun",
            "Jul",
            "Aug",
            "Sep",
            "Oct",
            "Nov",
            "Dez",
        },
        .am_pm = .{
            "vorm",
            "nach",
        },
    };

    // Français
    pub const fr: Localization = .{
        .day_names = .{
            "Dimanche",
            "Lundi",
            "Mardi",
            "Mercredi",
            "Jeudi",
            "Vendredi",
            "Samedi",
        },
        .day_abbr = .{
            "Dim",
            "Lun",
            "Mar",
            "Mer",
            "Jeu",
            "Ven",
            "Sam",
        },
        .month_names = .{
            "Janvier",
            "Février",
            "Mars",
            "Avril",
            "Mai",
            "Juin",
            "Juillet",
            "Août",
            "Septembre",
            "Octobre",
            "Novembre",
            "Décembre",
        },
        .month_abbr = .{
            "Jan",
            "Fev",
            "Mar",
            "Avr",
            "Mai",
            "Jun",
            "Jul",
            "Aou",
            "Sep",
            "Oct",
            "Nov",
            "Dec",
        },
        .am_pm = .{
            "avant-midi",
            "après-midi",
        },
    };

    // Español
    pub const es: Localization = .{
        .day_names = .{
            "Domingo",
            "Lunes",
            "Martes",
            "Miércoles",
            "Jueves",
            "Viernes",
            "Sábado",
        },
        .day_abbr = .{
            "Dom",
            "Lun",
            "Mar",
            "Mie",
            "Jue",
            "Vie",
            "Sab",
        },
        .month_names = .{
            "Enero",
            "Febrero",
            "Marzo",
            "Abril",
            "Mayo",
            "Junio",
            "Julio",
            "Agosto",
            "Septiembre",
            "Octubre",
            "Noviembre",
            "Diciembre",
        },
        .month_abbr = .{
            "Ene",
            "Feb",
            "Mar",
            "Abr",
            "May",
            "Jun",
            "Jul",
            "Ago",
            "Sep",
            "Oct",
            "Nov",
            "Dic",
        },
        .am_pm = .{
            "AM",
            "PM",
        },
    };

    // ### TODO ### Add more localizations
};

pub const default_localization = Localization{};

/// A timezone.  The value is the offset in minutes from UTC.
pub const Timezone = enum(i16) {
    UTC = 0,
    _,

    pub const Z = Timezone.UTC;

    /// Convert a string in the form "±00:00" or "±0000" to a Timezone
    /// This allows for leading characters so "UTC+00:00" or "UTC-0000" are also valid.
    pub fn from_string(in_string: []const u8) Error!Timezone {
        // Look for a leading + or -
        var i: usize = 0;

        while (i < in_string.len) : (i += 1) {
            if (in_string[i] == '+' or in_string[i] == '-') break;
        }

        const is_minus = in_string[i] == '-';
        i += 1;

        var hour_offset: u16 = undefined;

        if (in_string[i] < '0' or in_string[i] > '1') return error.InvalidTimezone;
        hour_offset = 10 * (in_string[i] - '0');
        i += 1;

        if (in_string[i] < '0' or in_string[i] > '9') return error.InvalidTimezone;
        hour_offset += in_string[i] - '0';
        i += 1;

        if (hour_offset > 14) return error.InvalidTimezone;

        if (in_string[i] == ':') i += 1;

        var minute_offset: i16 = undefined;

        if (in_string[i] < '0' or in_string[i] > '5') return error.InvalidTimezone;
        minute_offset = 10 * (in_string[i] - '0');
        i += 1;

        if (in_string[i] < '0' or in_string[i] > '9') return error.InvalidTimezone;
        minute_offset += @intCast(in_string[i] - '0');
        i += 1;

        if (minute_offset > 59) return error.InvalidTimezone;

        minute_offset += @intCast(hour_offset * 60);

        if (is_minus) {
            minute_offset = -minute_offset;
        }

        return @fromBackingInt(minute_offset);
    }

    /// Convert a Timezone to a string like "+00:00" or "-00:00"
    ///
    /// Parameters:
    ///
    /// * `out_string` - The buffer to write the string to
    /// * `separator` - An optional separator to add between  the hours and minutes
    ///                 defaults to ":" if null
    pub fn to_string(self: Timezone, out_string: []u8, separator: ?[]const u8) Error!usize {
        if (out_string.len < 5 + (separator orelse @as([]const u8, ":")).len) return error.NotEnoughSpace;

        const minus = @backingInt(self) < 0;

        var m = @abs(@backingInt(self));
        const h = m / 60;
        m = m % 60;

        var i: usize = 0;

        if (minus) {
            out_string[i] = '-';
        } else {
            out_string[i] = '+';
        }
        i += 1;

        _ = int_to_string_padded(out_string[i..], h, 2);
        i += 2;

        if (separator) |sep| {
            if (sep.len > 0) {
                std.mem.copyForwards(u8, out_string[i..], sep);
                i += sep.len;
            }
        } else {
            out_string[i] = ':';
            i += 1;
        }

        _ = int_to_string_padded(out_string[i..], m, 2);
        i += 2;

        return i;
    }

    /// Compute the offset in milliseconds between two timezones
    /// This number is the number of milliseconds to add to a time in the this timezone
    /// to get the time in the other timezone
    pub fn offset(self: Timezone, other: Timezone) i64 {
        var delta: i64 = @backingInt(other);
        delta -= @backingInt(self);
        delta *= 60_000;
        return delta;
    }
};

/// Check a DateTime for validity
pub fn is_valid(self: DateTime) Error!void {
    if (self.year == 0) return error.InvalidYear;
    if (self.day < 1 or self.day > days_in_month(self.year, self.month)) return error.InvalidDay;
    if (self.hour < 0 or self.hour > 23) return error.InvalidHour;
    if (self.minute < 0 or self.minute > 59) return error.InvalidMinute;
    if (self.second < 0 or self.second > 59) return error.InvalidSecond;
    if (self.millisecond < 0 or self.millisecond > 999) return error.InvalidMillisecond;
    return;
}

const last_representable: DateTime = .{
    .year = std.math.maxInt(u16),
    .month = 12,
    .day = 31,
    .hour = 23,
    .minute = 59,
    .second = 59,
    .millisecond = 999,
};

// A westward timezone can display a date in 1969 for an instant after the Unix epoch.
// Even the largest offset representable by Timezone is less than a year.
const calendar_start_year = 1969;
const epoch_from_calendar_start = 365 * 24 * 60 * 60 * 1000;

/// Create a DateTime from milliseconds since 1970-01-01 00:00:00 UTC.
/// Timestamps past the end of year 65535 saturate to the last representable date and time.
pub fn from_timestamp(in_time: u64) DateTime {
    return from_timestamp_in_timezone(in_time, .UTC) orelse last_representable;
}

fn shift_timestamp(value: u64, delta: i64) ?u64 {
    return if (delta < 0)
        std.math.sub(u64, value, @abs(delta)) catch null
    else
        std.math.add(u64, value, @intCast(delta)) catch null;
}

fn from_timestamp_in_timezone(in_time: u64, timezone: Timezone) ?DateTime {
    var input = shift_timestamp(in_time, epoch_from_calendar_start + Timezone.UTC.offset(timezone)) orelse return null;

    const millisecond = input % 1_000;
    input /= 1_000;
    const second = input % 60;
    input /= 60;
    const minute = input % 60;
    input /= 60;
    const hour = input % 24;
    input /= 24;

    // The rest are a bit trickier

    var day = input;
    var year: u16 = calendar_start_year;

    while (true) {
        const days_in_year: u16 = if (is_leap_year(year)) 366 else 365;
        if (day < days_in_year) break;
        day -= days_in_year;
        year = std.math.add(u16, year, 1) catch return null;
    }

    // Now we need to find the month
    var month: u4 = 1;

    while (true) {
        const days = days_in_month(year, month);
        if (day < days) break;
        day -= days;
        month += 1;
    }

    return .{
        .year = year,
        .month = month,
        .day = @intCast(day + 1),
        .hour = @intCast(hour),
        .minute = @intCast(minute),
        .second = @intCast(second),
        .millisecond = @intCast(millisecond),
        .timezone = timezone,
    };
}

/// Convert a DateTime to a timestamp in milliseconds since the epoch
/// 1970-01-01 00:00:00 UTC.
///
/// Returns InvalidYear if the represented instant precedes the UTC epoch.
pub fn timestamp(self: DateTime) Error!u64 {
    try self.is_valid();

    if (self.year < calendar_start_year) return error.InvalidYear;

    const leap_year = is_leap_year(self.year);

    // Count the days since the start of the local calendar.
    var result: u64 = @as(u64, self.year - calendar_start_year) * 365;

    // Add leap years
    for (calendar_start_year..self.year) |y| {
        if (is_leap_year(@intCast(y))) {
            result += 1;
        }
    }

    // Add days in previous months

    switch (self.month) {
        1 => result += 0,
        2 => result += 31,
        3 => result += 59,
        4 => result += 90,
        5 => result += 120,
        6 => result += 151,
        7 => result += 181,
        8 => result += 212,
        9 => result += 243,
        10 => result += 273,
        11 => result += 304,
        12 => result += 334,
        else => unreachable,
    }

    if (self.month > 2 and leap_year) {
        result += 1;
    }

    // Add in days in this month

    result += @as(u64, self.day) - 1;

    // now add in hours, minutes and seconds, converting to seconds as we go

    result *= 24;
    result += @as(u64, self.hour);
    result *= 60;
    result += @as(u64, self.minute);
    result *= 60;
    result += @as(u64, self.second);

    // Add milliseconds

    result *= 1_000;
    result += @as(u64, self.millisecond);

    return shift_timestamp(result, self.timezone.offset(.UTC) - epoch_from_calendar_start) orelse error.InvalidYear;
}

/// Shift the instant by a number of milliseconds and keep its timezone.
/// Returns InvalidOffset if the result precedes the UTC epoch or exceeds the local calendar range.
pub fn offset(self: DateTime, offset_ms: i64) Error!DateTime {
    if (offset_ms == 0) return self;

    const t = try self.timestamp();
    const shifted = shift_timestamp(t, offset_ms) orelse return error.InvalidOffset;
    return from_timestamp_in_timezone(shifted, self.timezone) orelse error.InvalidOffset;
}

/// Represent the same instant in another timezone.
pub fn to_timezone(self: DateTime, tz: Timezone) Error!DateTime {
    if (self.timezone == tz) return self;
    return from_timestamp_in_timezone(try self.timestamp(), tz) orelse error.InvalidOffset;
}

/// Compute the day of the week for a given date
pub fn day_of_week(self: DateTime) DayOfWeek {
    var y: u16 = self.year;
    var m: u16 = self.month;

    if (m < 3) {
        y -= 1;
        m += 12;
    }

    const c = y / 100;
    y = y % 100;

    var dow: i32 = (13 * (m + 1) / 5) + y + (y / 4) + (c / 4) + self.day;
    dow -= 2 * c;

    return @fromBackingInt(@intCast(@mod(dow - 1, 7)));
}

const max_four_digit_year = 9999;
const first_five_digit_utc_timestamp = 253_402_300_800_000; // 10000-01-01 00:00:00 UTC

/// Convert the DateTime to an ISO 8601 string with a four-digit local year.
/// Returns InvalidYear when the local year exceeds 9999.
pub fn to_iso_8601(self: DateTime, out_string: []u8) !usize {
    if (self.year > max_four_digit_year) return error.InvalidYear;

    if (self.timezone != .UTC) {
        if (self.millisecond == 0) {
            return try self.to_string(out_string, "%Y-%m-%dT%H:%M:%S%z", null);
        }

        return try self.to_string(out_string, "%Y-%m-%dT%H:%M:%S.%f%z", null);
    }

    if (self.millisecond == 0) {
        return try self.to_string(out_string, "%Y-%m-%dT%H:%M:%SZ", null);
    }

    return try self.to_string(out_string, "%Y-%m-%dT%H:%M:%S.%fZ", null);
}

/// Convert the DateTime to an RFC 7231 string in the format
/// ddd, DD MMM YYYY HH:MM:SS GMT.
/// Returns InvalidYear when the UTC year exceeds 9999.
pub fn to_rfc_7231(self: DateTime, out_string: []u8) !usize {
    var utc_date = self;
    if (self.timezone != .UTC) {
        const utc_timestamp = try self.timestamp();
        if (utc_timestamp >= first_five_digit_utc_timestamp) return error.InvalidYear;
        utc_date = from_timestamp(utc_timestamp);
    } else if (self.year > max_four_digit_year) {
        return error.InvalidYear;
    }

    return try utc_date.to_string(out_string, "%a, %d %b %Y %H:%M:%S GMT", null);
}

/// Format date time to string:
///
/// For %Y, returns NotEnoughSpace if the remaining buffer cannot hold the year
/// padded to at least four digits, or InvalidYear if the year exceeds 9999.
///
/// Format characters:
///
/// %a    Abbreviated weekday name.                                  Sun, Mon, ...
/// %A    Full weekday name.                                         Sunday, Monday, ...
/// %w    Weekday as a decimal number.                               0, 1, ..., 6
///
/// %d    Day of the month as a zero-padded decimal.                 01, 02, ..., 31
/// %-d   Day of the month as a decimal number.                      1, 2, ..., 30
///
/// %b    Abbreviated month name.                                    Jan, Feb, ..., Dec
/// %B    Full month name.                                           January, February, ...
/// %m    Month as a zero-padded decimal number.                     01, 02, ..., 12
/// %-m   Month as a decimal number.                                 1, 2, ..., 12
///
/// %y    Year without century as a zero-padded decimal number.      00, 01, ..., 99
/// %-y   Year without century as a decimal number.                  0, 1, ..., 99
/// %Y    Four-digit year as a zero-padded decimal number.          0000, ..., 9999
///
/// %H    Hour (24-hour clock) as a zero-padded decimal number.      00, 01, ..., 23
/// %-H   Hour (24-hour clock) as a decimal number.                  0, 1, ..., 23
/// %I    Hour (12-hour clock) as a zero-padded decimal number.      01, 02, ..., 12
/// %-I   Hour (12-hour clock) as a decimal number.                  1, 2, ... 12
/// %p    AM or PM indicator
///
/// %M    Minute as a zero-padded decimal number.                    00, 01, ..., 59
/// %-M   Minute as a decimal number.                                0, 1, ..., 59
///
/// %S    Second as a zero-padded decimal number.                    00, 01, ..., 59
/// %-S   Second as a decimal number.                                0, 1, ..., 59
///
/// %f    Millisecond as a decimal number, zero-padded on the left.  000 - 999
///
/// %z    UTC offset in the form +HHMM or -HHMM.                      +0000 - +1400 or -0000 - -1400
/// %Z    UTC offset in the form +HH:MM or -HH:MM.                     +00:00 - +14:00 or -00:00 - -14:00
///
/// %%    A literal '%' character.                                   %
pub fn to_string(self: DateTime, out_string: []u8, format: []const u8, localization: ?Localization) Error!usize {
    var i: usize = 0;
    var f: usize = 0;

    const l10n = localization orelse Localization.en;

    while (f < format.len) {
        if (format[f] == '%') {
            f += 1;
            if (f >= format.len) break;
            switch (format[f]) {
                'a' => {
                    const val = l10n.day_abbr[@backingInt(self.day_of_week())];
                    if (i + val.len > out_string.len) return error.NotEnoughSpace;
                    std.mem.copyForwards(u8, out_string[i..], val);
                    i += val.len;
                },
                'A' => {
                    const val = l10n.day_names[@backingInt(self.day_of_week())];
                    if (i + val.len > out_string.len) return error.NotEnoughSpace;
                    std.mem.copyForwards(u8, out_string[i..], val);
                    i += val.len;
                },
                'w' => {
                    if (i + 1 > out_string.len) return error.NotEnoughSpace;
                    i += int_to_string_padded(out_string[i..], @backingInt(self.day_of_week()), 1);
                },
                'd' => {
                    if (i + 2 > out_string.len) return error.NotEnoughSpace;
                    i += int_to_string_padded(out_string[i..], self.day, 2);
                },
                'm' => {
                    if (i + 2 > out_string.len) return error.NotEnoughSpace;
                    i += int_to_string_padded(out_string[i..], self.month, 2);
                },
                'b' => {
                    const val = l10n.month_abbr[self.month - 1];
                    if (i + val.len > out_string.len) return error.NotEnoughSpace;
                    std.mem.copyForwards(u8, out_string[i..], val);
                    i += val.len;
                },
                'B' => {
                    const val = l10n.month_names[self.month - 1];
                    if (i + val.len > out_string.len) return error.NotEnoughSpace;
                    std.mem.copyForwards(u8, out_string[i..], val);
                    i += val.len;
                },
                'y' => {
                    if (i + 2 > out_string.len) return error.NotEnoughSpace;
                    i += int_to_string_padded(out_string[i..], self.year % 100, 2);
                },
                'Y' => {
                    const digits: usize = if (self.year > max_four_digit_year) 5 else 4;
                    if (out_string.len - i < digits) return error.NotEnoughSpace;
                    if (digits > 4) return error.InvalidYear;
                    i += int_to_string_padded(out_string[i..], self.year, 4);
                },
                'H' => {
                    if (i + 2 > out_string.len) return error.NotEnoughSpace;
                    i += int_to_string_padded(out_string[i..], self.hour, 2);
                },
                'I' => {
                    if (i + 2 > out_string.len) return error.NotEnoughSpace;
                    const hour = if (self.hour == 0) 12 else self.hour % 12;
                    i += int_to_string_padded(out_string[i..], hour, 2);
                },
                'p' => {
                    const val = l10n.am_pm[if (self.hour < 12) 0 else 1];
                    if (i + val.len > out_string.len) return error.NotEnoughSpace;
                    std.mem.copyForwards(u8, out_string[i..], val);
                    i += val.len;
                },
                'M' => {
                    if (i + 2 > out_string.len) return error.NotEnoughSpace;
                    i += int_to_string_padded(out_string[i..], self.minute, 2);
                },
                'S' => {
                    if (i + 2 > out_string.len) return error.NotEnoughSpace;
                    i += int_to_string_padded(out_string[i..], self.second, 2);
                },
                'f' => {
                    if (i + 3 > out_string.len) return error.NotEnoughSpace;
                    i += int_to_string_padded(out_string[i..], self.millisecond, 3);
                },
                'z' => {
                    if (i + 6 > out_string.len) return error.NotEnoughSpace;
                    i += try self.timezone.to_string(out_string[i..], "");
                },
                'Z' => {
                    if (i + 6 > out_string.len) return error.NotEnoughSpace;
                    i += try self.timezone.to_string(out_string[i..], null);
                },
                '%' => {
                    if (i + 1 > out_string.len) return error.NotEnoughSpace;
                    out_string[i] = '%';
                    i += 1;
                },
                '-' => {
                    f += 1;
                    if (f >= format.len) break;
                    switch (format[f]) {
                        'd' => {
                            if (i + 2 > out_string.len) return error.NotEnoughSpace;
                            i += int_to_string(out_string[i..], self.day);
                        },
                        'm' => {
                            if (i + 2 > out_string.len) return error.NotEnoughSpace;
                            i += int_to_string(out_string[i..], self.month);
                        },
                        'y' => {
                            if (i + 2 > out_string.len) return error.NotEnoughSpace;
                            i += int_to_string(out_string[i..], self.year % 100);
                        },
                        'H' => {
                            if (i + 2 > out_string.len) return error.NotEnoughSpace;
                            i += int_to_string(out_string[i..], self.hour);
                        },
                        'I' => {
                            if (i + 2 > out_string.len) return error.NotEnoughSpace;
                            const hour = if (self.hour == 0) 12 else self.hour % 12;
                            i += int_to_string(out_string[i..], hour);
                        },
                        'M' => {
                            if (i + 2 > out_string.len) return error.NotEnoughSpace;
                            i += int_to_string(out_string[i..], self.minute);
                        },
                        'S' => {
                            if (i + 2 > out_string.len) return error.NotEnoughSpace;
                            i += int_to_string(out_string[i..], self.second);
                        },
                        else => return error.InvalidFormat,
                    }
                },
                else => return error.InvalidFormat,
            }
            f += 1;
        } else {
            if (i + 1 > out_string.len) return error.NotEnoughSpace;
            out_string[i] = format[f];
            i += 1;
            f += 1;
        }
    }

    return i;
}

/// Determine if a year is a leap year
pub fn is_leap_year(year: u16) bool {
    return year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
}

/// Determine the number of days in a month
pub fn days_in_month(year: u16, month: u4) u5 {
    switch (month) {
        1, 3, 5, 7, 8, 10, 12 => return 31,
        4, 6, 9, 11 => return 30,
        2 => return if (is_leap_year(year)) 29 else 28,
        else => unreachable,
    }
}

fn int_to_string(out_string: []u8, int: u32) usize {
    return std.fmt.printInt(out_string, int, 10, .lower, .{});
}

fn int_to_string_padded(out_string: []u8, int: u32, width: usize) usize {
    return std.fmt.printInt(out_string, int, 10, .lower, .{ .fill = '0', .width = width });
}

test "DateTime-Conversion" {
    const ts = 1110388142 * 1000 + 320;
    const dt = DateTime.from_timestamp(ts);

    try std.testing.expect(dt.year == 2005);
    try std.testing.expect(dt.month == 3);
    try std.testing.expect(dt.day == 9);
    try std.testing.expect(dt.hour == 17);
    try std.testing.expect(dt.minute == 9);
    try std.testing.expect(dt.second == 2);
    try std.testing.expect(dt.millisecond == 320);

    try std.testing.expect(try dt.timestamp() == ts);

    try std.testing.expect(dt.day_of_week() == .Wednesday);

    const tz = try Timezone.from_string("UTC+08:00");
    const dt1 = try dt.to_timezone(tz);

    try std.testing.expect(dt1.year == 2005);
    try std.testing.expect(dt1.month == 3);
    try std.testing.expect(dt1.day == 10);
    try std.testing.expect(dt1.hour == 1);
    try std.testing.expect(dt1.minute == 9);
    try std.testing.expect(dt1.second == 2);
    try std.testing.expect(dt1.millisecond == 320);
}

test "TimeZone-Compare" {
    const tz1 = Timezone.UTC;
    const tz2 = try Timezone.from_string("UTC-04:00");

    try std.testing.expect(tz1.offset(tz2) == -4 * 60 * 60 * 1000);
}

test "DateTime to string" {
    const ts = 1110388142 * 1000 + 320;
    const dt = DateTime.from_timestamp(ts);

    var buf: [128]u8 = undefined;
    const len = try dt.to_string(&buf, "%a-%A-%w-%d-%-d-%b-%B-%m-%-m-%y-%-y-%Y-%H-%-H-%I-%-I-%p-%M-%-M-%S-%-S-%f-%z-%Z-%%100", .de);

    try std.testing.expectEqualStrings("Mit-Mittwoch-3-09-9-Mar-März-03-3-05-5-2005-17-17-05-5-nach-09-9-02-2-320-+0000-+00:00-%100", buf[0..len]);
}

test "Boundary Conditions - Year" {
    const ts = 1767225599_999;
    var dt = DateTime.from_timestamp(ts);

    try std.testing.expect(dt.year == 2025);
    try std.testing.expect(dt.month == 12);
    try std.testing.expect(dt.day == 31);
    try std.testing.expect(dt.hour == 23);
    try std.testing.expect(dt.minute == 59);
    try std.testing.expect(dt.second == 59);
    try std.testing.expect(dt.millisecond == 999);

    dt = try dt.offset(1);

    try std.testing.expect(dt.year == 2026);
    try std.testing.expect(dt.month == 1);
    try std.testing.expect(dt.day == 1);
    try std.testing.expect(dt.hour == 0);
    try std.testing.expect(dt.minute == 0);
    try std.testing.expect(dt.second == 0);
    try std.testing.expect(dt.millisecond == 0);

    try std.testing.expect(try dt.timestamp() == ts + 1);
}

test "Boundary Conditions - Feb/Mar - Non-Leap Year" {
    const ts = 1740787199_999;
    var dt = DateTime.from_timestamp(ts);

    try std.testing.expect(dt.year == 2025);
    try std.testing.expect(dt.month == 2);
    try std.testing.expect(dt.day == 28);
    try std.testing.expect(dt.hour == 23);
    try std.testing.expect(dt.minute == 59);
    try std.testing.expect(dt.second == 59);
    try std.testing.expect(dt.millisecond == 999);

    dt = try dt.offset(1);

    try std.testing.expect(dt.year == 2025);
    try std.testing.expect(dt.month == 3);
    try std.testing.expect(dt.day == 1);
    try std.testing.expect(dt.hour == 0);
    try std.testing.expect(dt.minute == 0);
    try std.testing.expect(dt.second == 0);
    try std.testing.expect(dt.millisecond == 0);

    try std.testing.expect(try dt.timestamp() == ts + 1);
}

test "Boundary Conditions - Feb/Mar - Leap Year" {
    const ts = 1709164799_999;
    var dt = DateTime.from_timestamp(ts);

    try std.testing.expect(dt.year == 2024);
    try std.testing.expect(dt.month == 2);
    try std.testing.expect(dt.day == 28);
    try std.testing.expect(dt.hour == 23);
    try std.testing.expect(dt.minute == 59);
    try std.testing.expect(dt.second == 59);
    try std.testing.expect(dt.millisecond == 999);

    dt = try dt.offset(1);

    try std.testing.expect(dt.year == 2024);
    try std.testing.expect(dt.month == 2);
    try std.testing.expect(dt.day == 29);
    try std.testing.expect(dt.hour == 0);
    try std.testing.expect(dt.minute == 0);
    try std.testing.expect(dt.second == 0);
    try std.testing.expect(dt.millisecond == 0);

    dt = try dt.offset(24 * 60 * 60 * 1000);

    try std.testing.expect(dt.year == 2024);
    try std.testing.expect(dt.month == 3);
    try std.testing.expect(dt.day == 1);
    try std.testing.expect(dt.hour == 0);
    try std.testing.expect(dt.minute == 0);
    try std.testing.expect(dt.second == 0);
    try std.testing.expect(dt.millisecond == 0);

    try std.testing.expect(try dt.timestamp() == ts + 1 + 24 * 60 * 60 * 1000);
}

test "from_timestamp handles the last day of a leap year" {
    const last_day: DateTime = .{
        .year = 2024,
        .month = 12,
        .day = 31,
        .hour = 23,
        .minute = 59,
        .second = 59,
        .millisecond = 999,
    };
    const ts = try last_day.timestamp();
    try std.testing.expectEqual(last_day, DateTime.from_timestamp(ts));
    const next = DateTime.from_timestamp(ts + 1);
    try std.testing.expectEqual(2025, next.year);
    try std.testing.expectEqual(1, next.month);
    try std.testing.expectEqual(1, next.day);
}

test "from_timestamp handles the full year range" {
    const year_4096: DateTime = .{
        .year = 4096,
        .month = 1,
        .day = 1,
        .hour = 0,
        .minute = 0,
        .second = 0,
        .millisecond = 0,
    };
    try std.testing.expectEqual(year_4096, DateTime.from_timestamp(try year_4096.timestamp()));

    const last: DateTime = .{
        .year = std.math.maxInt(u16),
        .month = 12,
        .day = 31,
        .hour = 23,
        .minute = 59,
        .second = 59,
        .millisecond = 999,
    };
    const ts = try last.timestamp();
    try std.testing.expectEqual(last, DateTime.from_timestamp(ts));
    try std.testing.expectEqual(last, DateTime.from_timestamp(ts + 1));
    try std.testing.expectEqual(last, DateTime.from_timestamp(std.math.maxInt(u64)));
}

test "offset checks negative offsets and both calendar bounds" {
    const dt = DateTime.from_timestamp(1000);
    try std.testing.expectEqual(DateTime.from_timestamp(1), try dt.offset(-999));
    try std.testing.expectEqual(DateTime.from_timestamp(0), try dt.offset(-1000));
    try std.testing.expectError(error.InvalidOffset, dt.offset(-1001));
    try std.testing.expectError(error.InvalidOffset, dt.offset(std.math.minInt(i64)));
    try std.testing.expectError(error.InvalidOffset, dt.offset(std.math.maxInt(i64)));
}

test "timezone conversion preserves the instant and HTTP date" {
    const utc = DateTime.from_timestamp(1_704_715_200_000); // 2024-01-08 12:00 UTC
    const east = try Timezone.from_string("+02:00");
    const west = try Timezone.from_string("-05:30");

    const local = try utc.to_timezone(east);
    try std.testing.expectEqual(14, local.hour);
    try std.testing.expectEqual(utc, try local.to_timezone(.UTC));
    try std.testing.expectEqual(try utc.timestamp(), try local.timestamp());
    const other = try local.to_timezone(west);
    try std.testing.expectEqual(6, other.hour);
    try std.testing.expectEqual(30, other.minute);
    try std.testing.expectEqual(try utc.timestamp(), try other.timestamp());

    var buffer: [29]u8 = undefined;
    const len = try local.to_rfc_7231(&buffer);
    try std.testing.expectEqualStrings("Mon, 08 Jan 2024 12:00:00 GMT", buffer[0..len]);
}

test "negative offsets preserve the source timezone" {
    const ts = 1_704_715_200_000;
    const east = try Timezone.from_string("+02:00");
    const local = try DateTime.from_timestamp(ts).to_timezone(east);
    const shifted = try local.offset(-3 * 60 * 60 * 1000);

    try std.testing.expectEqual(east, shifted.timezone);
    try std.testing.expectEqual(11, shifted.hour);
    try std.testing.expectEqual(ts - 3 * 60 * 60 * 1000, try shifted.timestamp());
}

test "timezone conversion crosses the local epoch boundary" {
    const west = try Timezone.from_string("-05:30");
    const epoch = DateTime.from_timestamp(0);
    const local = try epoch.to_timezone(west);
    try std.testing.expectEqual(1969, local.year);
    try std.testing.expectEqual(12, local.month);
    try std.testing.expectEqual(31, local.day);
    try std.testing.expectEqual(18, local.hour);
    try std.testing.expectEqual(30, local.minute);
    try std.testing.expectEqual(0, try local.timestamp());
    try std.testing.expectEqual(epoch, try local.to_timezone(.UTC));
    try std.testing.expectError(error.InvalidOffset, local.offset(-1));
}

test "day of week and HTTP date handle Saturday" {
    const utc = DateTime.from_timestamp(1_704_542_400_000); // 2024-01-06 12:00 UTC
    try std.testing.expectEqual(.Saturday, utc.day_of_week());

    var buffer: [29]u8 = undefined;
    const len = try utc.to_rfc_7231(&buffer);
    try std.testing.expectEqualStrings("Sat, 06 Jan 2024 12:00:00 GMT", buffer[0..len]);
}

test "strftime rejects years wider than four digits" {
    const year_10000 = DateTime.from_timestamp(253_402_300_800_000);
    try std.testing.expectEqual(10000, year_10000.year);

    var buffer: [5]u8 = undefined;
    try std.testing.expectError(error.NotEnoughSpace, year_10000.to_string(buffer[0..4], "%Y", null));
    try std.testing.expectError(error.InvalidYear, year_10000.to_string(&buffer, "%Y", null));

    const year_9999 = DateTime.from_timestamp(253_402_300_799_999);
    const len = try year_9999.to_string(buffer[0..4], "%Y", null);
    try std.testing.expectEqualStrings("9999", buffer[0..len]);
}

test "HTTP date rejects wide years in UTC" {
    const year_10000 = DateTime.from_timestamp(253_402_300_800_000);
    const west = try Timezone.from_string("-02:00");
    const east = try Timezone.from_string("+02:00");
    var buffer: [40]u8 = undefined;
    try std.testing.expectError(error.InvalidYear, year_10000.to_rfc_7231(&buffer));
    const local_9999 = try year_10000.to_timezone(west);
    try std.testing.expectEqual(9999, local_9999.year);
    try std.testing.expectError(error.InvalidYear, local_9999.to_rfc_7231(&buffer));

    const local_65535: DateTime = .{
        .year = 65535,
        .month = 12,
        .day = 31,
        .hour = 23,
        .minute = 0,
        .second = 0,
        .millisecond = 0,
        .timezone = west,
    };
    try std.testing.expectError(error.InvalidYear, local_65535.to_rfc_7231(&buffer));

    const year_9999 = DateTime.from_timestamp(253_402_300_799_999);
    const local_10000 = try year_9999.to_timezone(east);
    try std.testing.expectEqual(10000, local_10000.year);
    const len = try local_10000.to_rfc_7231(&buffer);
    try std.testing.expectEqualStrings("Fri, 31 Dec 9999 23:59:59 GMT", buffer[0..len]);
}

test "ISO 8601 rejects wide local years" {
    const year_10000 = DateTime.from_timestamp(253_402_300_800_000);
    var buffer: [40]u8 = undefined;
    try std.testing.expectError(error.InvalidYear, year_10000.to_iso_8601(&buffer));

    const year_9999 = DateTime.from_timestamp(253_402_300_799_999);
    const local_10000 = try year_9999.to_timezone(try Timezone.from_string("+02:00"));
    try std.testing.expectError(error.InvalidYear, local_10000.to_iso_8601(&buffer));
    const len = try year_9999.to_iso_8601(&buffer);
    try std.testing.expectEqualStrings("9999-12-31T23:59:59.999Z", buffer[0..len]);
}
