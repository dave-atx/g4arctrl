# `tmhi daemon`: sampling, the RAM buffer and its flush, syslog lines and
# notifications. The fake sleep moves the clock a minute per sample.
# shellcheck shell=sh disable=SC2154,SC2016 # T, RC, RUN: lib.sh; on-sleep code is single-quoted

N41="registered n41 100 -94 23 1234567 101 123 501390"
N25="registered n25 20 -93 14 1234567 102 124 396970"

test_samples_buffered_then_flushed_on_stop() {
	clock 10
	daemon 3
	eq "$RC" 0 "exit status"
	f="$T/hist/history-2026-11-04.tsv"
	eq "$(head -n 1 "$f" | cut -f1-3)" "ts	reg	nr_bands" header
	eq "$(samples)" 3 samples
	eq "$(lines "$RUN/history.buf")" 0 "left in RAM"
	eq "$(json .health.level "$RUN/latest.json")" ok level
}

test_flush_every_flush_minutes() {
	cfg flush_minutes 5
	clock 10
	# What is on flash while the daemon still runs, after the sample at 15.
	echo 'at 16 && cat "$T"/hist/history-*.tsv >"$T/mid"' >"$T/on-sleep"
	daemon 7
	eq "$(grep -c '^[0-9]' "$T/mid")" 6 "samples on flash after 6 minutes"
}

# History columns changed (an upgrade): the new samples go under a new
# header in the same file, and the earlier ones still read.
test_flush_with_other_columns_adds_header() {
	printf 'ts\treg\tnr_bands\n%s\tregistered\tn25\n' $((BASE + 60)) >"$T/hist/history-2026-11-04.tsv"
	clock 10
	daemon 1
	f="$T/hist/history-2026-11-04.tsv"
	eq "$(grep -c '^ts' "$f")" 2 "header lines"
	eq "$(grep -c '^[0-9]' "$f")" 2 samples
	[ ! -f "$f.old" ] || fail "file set aside"
	tmhi history --json -s 1d
	eq "$(json '[.bands[].key] | sort | join(",")')" "n25,n41 100 MHz" bands
}

# A sample takes time (a second or two on a router, more when the gateway
# is slow). Sleeping a whole interval after it made samples drift and skip
# a minute about once an hour; they stay on the clock instead.
test_samples_stay_on_the_minute() {
	clock 10
	echo 'echo $(($(cat "$T/now") + 2)) >"$T/now"' >"$T/on-sleep"
	daemon 5
	eq "$(cut -f1 "$T/hist/history-2026-11-04.tsv" | grep '^[0-9]' | while read -r t; do echo $(((t - BASE) % 60)); done | tr '\n' ' ')" \
		"0 2 2 2 2 " "seconds past the minute"
}

test_antenna_in_history() {
	clock 10
	daemon 1
	tmhi history --raw -s 1h
	has "Internal_omni"
}

test_old_history_pruned() {
	cfg retention_days 2
	printf 'ts\treg\n%s\tregistered\n' $((BASE - 5 * 86400)) >"$T/hist/history-2026-10-30.tsv"
	printf '%s\treboot\tauto\tok\tn25\n%s\treboot\tauto\tok\tn25\n' $((BASE - 5 * 86400)) $((BASE - 3600)) >"$T/hist/events.tsv"
	clock 10
	daemon 1
	[ ! -f "$T/hist/history-2026-10-30.tsv" ] || fail "old file kept"
	eq "$(lines "$T/hist/events.tsv")" 1 "events kept"
}

# At boot the daemon starts before the network is up, and an upgrade or a
# settings change restarts it: the first samples found no gateway and
# showed as "(unreachable)" in the history. Until the gateway first answers
# (for up to 5 minutes), that's not news.
test_unreachable_at_start_not_recorded() {
	down_until 12
	clock 10
	daemon 4
	eq "$(samples)" 2 samples
	eq "$(cut -f2 "$T"/hist/history-*.tsv | sort -u | tr '\n' ' ')" "reg registered " "kinds of sample"
	[ ! -f "$T/syslog" ] || fail "syslog: $(cat "$T/syslog")"
}

test_unreachable_at_start_kept_after_5_minutes() {
	gateway down
	clock 10
	daemon 7
	eq "$(samples)" 2 "samples (after 5 minutes)"
	eq "$(grep -c 'No answer from the gateway' "$T/syslog")" 1 "syslog lines"
	eq "$(json .health.level "$RUN/latest.json")" down level
}

# Once it has answered, an outage is news right away, logged once per stretch.
test_outage_after_start_recorded_and_logged_once() {
	clock 10
	cat >"$T/on-sleep" <<-'E'
		at 12 && : >"$T/gw/down"
		at 15 && rm -f "${T:?}/gw/down"
	E
	daemon 7
	eq "$(cut -f2 "$T/hist/history-2026-11-04.tsv" | tail -n +2 | uniq -c | awk '{ printf "%s %s,", $1, $2 }')" \
		"2 registered,3 unreachable,2 registered," samples
	eq "$(cut -d' ' -f2- "$T/syslog")" "warning No answer from the gateway: gateway gateway.test:8080 unreachable
notice The gateway is answering again after 3m" syslog
}

# In the 5 minutes after a reboot was sent, the gateway not answering is
# expected (the reboot is in the history already).
test_unreachable_after_reboot_not_recorded() {
	gateway down
	events <<-E
		8 manual ok n41 100 MHz
	E
	clock 10
	tmhi log
	eq "$(samples)" 0 "samples 2 minutes after"
	clock 14
	tmhi log
	eq "$(samples)" 1 "samples 6 minutes after"
}

# A notification when a reboot becomes recommended, once per bad stretch
# (and not again after a daemon restart), and one when it recovers.
test_notify_reboot_recommended_and_recovered() {
	gateway n25
	history <<-E
		0 $N41 x60
		60 $N25 x40
	E
	clock 100
	daemon 2
	daemon 2
	eq "$(grep -c 'Reboot recommended' "$T/syslog")" 1 "reboot-recommended lines"
	eq "$(jq -rs '[.[].action] | join(",")' "$T/ubus")" reboot-recommended "ubus events"
	eq "$(cat "$T/hotplug")" "tmhi ACTION=reboot-recommended LEVEL=reboot BAND=n25 20 MHz" hotplug
	grep -q 'warning Reboot recommended' "$T/syslog" || fail "not a warning"
	gateway n41
	daemon 1
	has "Recovered: on n41 100 MHz" "$T/syslog"
	eq "$(jq -rs '[.[].action] | join(",")' "$T/ubus")" reboot-recommended,recovered "ubus events"
}

test_notify_test() {
	clock 10
	tmhi notify-test
	eq "$RC" 0 "exit status"
	has "info tmhi test notification" "$T/syslog"
	has "ACTION=test" "$T/hotplug"
}

test_stop_flushes() {
	clock 10
	daemon 2
	tmhi flush
	eq "$RC" 0 "exit status"
	eq "$(samples)" 2 samples
}

# A software update restarts the gateway: the history showed only an
# unreachable stretch. The new version is recorded as an update at the time
# the gateway came up (from its uptime), once, and the first version seen
# is only remembered. It is a notification too.
test_software_update_recorded() {
	clock 10
	cat >"$T/on-sleep" <<-'E'
		at 12 && : >"$T/gw/down"
		at 14 && rm -f "${T:?}/gw/down" && jq '.device.softwareVersion = "1.00.20" | .time.upTime = 90' \
			"$T/gw/all.json" >"$T/gw/new.json" && mv "$T/gw/new.json" "$T/gw/all.json"
	E
	daemon 7
	eq "$(cat "$T/hist/firmware")" 1.00.20 "version remembered"
	eq "$(cat "$T/hist/events.tsv")" "$((BASE + 14 * 60 - 90))	update	1.00.18	1.00.20" events
	has "notice The gateway software was updated from 1.00.18 to 1.00.20" "$T/syslog"
	eq "$(jq -rs '[.[].action] | join(",")' "$T/ubus")" software-update "ubus events"
	eq "$(cat "$T/hotplug")" "tmhi ACTION=software-update LEVEL=ok BAND=n41 100 MHz" hotplug
	# The gateway not answering around it is part of the update.
	eq "$(changes 1h)" "12 update 1.00.18 -> 1.00.20" changes
	tmhi history -s 1h
	has "gateway software update  (1.00.18 → 1.00.20)"
	# A restart doesn't record it again.
	rm -f "${T:?}/on-sleep"
	daemon 2
	eq "$(lines "$T/hist/events.tsv")" 1 "events after a restart"
}

test_first_software_version_only_remembered() {
	clock 10
	tmhi log
	eq "$(cat "$T/hist/firmware")" 1.00.18 "version remembered"
	[ ! -f "$T/hist/events.tsv" ] || fail "events: $(cat "$T/hist/events.tsv")"
}

# An update is not a reboot tmhi sent: the gateway not answering right after
# one is still news.
test_unreachable_after_update_recorded() {
	gateway down
	printf '%s\tupdate\t1.00.18\t1.00.20\n' $((BASE + 8 * 60)) >"$T/hist/events.tsv"
	clock 10
	tmhi log
	eq "$(samples)" 1 samples
}
