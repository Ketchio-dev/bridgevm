//! A shared file keeps its modification time on both sides. The agent lists a
//! guest file's LastWriteTimeUtc in .NET's round-trip form
//! (`2026-11-08T00:05:12.1234567Z`); the host sends a Mac file's time as
//! milliseconds since the Unix epoch.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// Milliseconds since the Unix epoch of a listed guest time; None for any
/// other form or a time before 1970, which then simply is not copied.
pub fn guest_mtime_ms(listed: &str) -> Option<u128> {
    let (date, time) = listed.strip_suffix('Z')?.split_once('T')?;
    let mut date = date.splitn(3, '-').map(|part| part.parse::<i64>().ok());
    let (year, month, day) = (date.next()??, date.next()??, date.next()??);
    let (clock, fraction) = time.split_once('.').unwrap_or((time, ""));
    let mut clock = clock.splitn(3, ':').map(|part| part.parse::<i64>().ok());
    let (hour, minute, second) = (clock.next()??, clock.next()??, clock.next()??);
    // The guest sends this text: .NET's DateTime range (years 1-9999) bounds the arithmetic.
    if !(1..=9999).contains(&year) || !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    if !(0..=23).contains(&hour) || !(0..=59).contains(&minute) || !(0..=60).contains(&second) {
        return None;
    }
    if !fraction.bytes().all(|b| b.is_ascii_digit()) || fraction.len() > 7 {
        return None;
    }
    let millis: i64 = format!("{fraction:0<3}")[..3].parse().ok()?;
    let seconds = days_from_civil(year, month, day) * 86_400 + hour * 3_600 + minute * 60 + second;
    u128::try_from(seconds * 1_000 + millis).ok()
}

/// `LastWriteTimeUtc.ToString('o')` of a time in ms since 1970 (H. Hinnant's civil_from_days).
pub fn put_mtime(ms: u128) -> Option<String> {
    // DateTimeOffset.FromUnixTimeMilliseconds accepts no time after the year 9999.
    if ms > 253_402_300_799_999 {
        return None;
    }
    let (secs, millis) = ((ms / 1000) as i64, ms % 1000);
    let (days, clock) = (secs.div_euclid(86_400), secs.rem_euclid(86_400));
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let day_of_era = z - era * 146_097;
    let year_of_era = (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let mp = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = year_of_era + era * 400 + i64::from(month <= 2);
    let (hour, minute, second) = (clock / 3600, clock / 60 % 60, clock % 60);
    Some(format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}0000Z"))
}

/// A sent millisecond time has no sub-millisecond ticks in .NET's seven-digit listing.
/// Do not truncate a later guest edit within that same millisecond into a match.
pub fn matches_put_mtime(listed: &str, expected_ms: u128) -> bool {
    guest_mtime_ms(listed) == Some(expected_ms)
        && listed.strip_suffix('Z').and_then(|s| s.split_once('.'))
            .is_none_or(|(_, fraction)| fraction.bytes().skip(3).all(|b| b == b'0'))
}

pub fn system_time(mtime_ms: u128) -> Option<SystemTime> {
    UNIX_EPOCH.checked_add(Duration::from_millis(u64::try_from(mtime_ms).ok()?))
}

/// Days since 1970-01-01 of a proleptic Gregorian date (H. Hinnant's algorithm).
fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let year = if month <= 2 { year - 1 } else { year };
    let era = year.div_euclid(400);
    let year_of_era = year - era * 400;
    let day_of_year = (153 * ((month + 9) % 12) + 2) / 5 + day - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    era * 146_097 + day_of_era - 719_468
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn listed_guest_times_become_unix_milliseconds() {
        // Values from Windows PowerShell: [DateTimeOffset]::FromUnixTimeMilliseconds(n).UtcDateTime.ToString('o').
        for (ms, expected) in [
            (0, "1970-01-01T00:00:00.0000000Z"),
            (1_709_251_199_999, "2024-02-29T23:59:59.9990000Z"),
            (253_402_300_799_999, "9999-12-31T23:59:59.9990000Z"),
        ] {
            assert_eq!(put_mtime(ms).as_deref(), Some(expected));
        }
        assert_eq!(put_mtime(253_402_300_800_000), None);
        assert_eq!(guest_mtime_ms("1970-01-01T00:00:00.0000000Z"), Some(0));
        assert_eq!(guest_mtime_ms("2026-11-08T00:05:12.1234567Z"), Some(1_794_096_312_123));
        assert_eq!(guest_mtime_ms("2024-02-29T23:59:59.9990000Z"), Some(1_709_251_199_999));
        assert_eq!(guest_mtime_ms("2000-03-01T00:00:00Z"), Some(951_868_800_000));
        // DateTime.MaxValue; anything past it is guest text no .NET agent lists, refused before arithmetic.
        assert_eq!(guest_mtime_ms("9999-12-31T23:59:59.9999999Z"), Some(253_402_300_799_999));
        for overflowing in ["9223372036854775807-01-01T00:00:00Z", "10000-01-01T00:00:00Z",
                            "2026-01-01T9223372036854775807:00:00Z", "2026-01-01T00:00:-1Z"] {
            assert_eq!(guest_mtime_ms(overflowing), None, "{overflowing}");
        }
        for refused in ["", "2026-11-08T00:05:12", "2026-11-08 00:05:12Z", "1969-12-31T23:59:59.0000000Z",
                        "2026-13-01T00:00:00Z", "2026-11-08T00:05:12.12345678Z", "2026-11-08T00:05:12.+1Z"] {
            assert_eq!(guest_mtime_ms(refused), None, "{refused}");
        }
    }
}
