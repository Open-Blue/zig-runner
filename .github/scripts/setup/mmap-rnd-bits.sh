#!/usr/bin/env bash
# Sets the address randomisation that ThreadSanitizer can work with (vm.mmap_rnd_bits=28).
#
#   mmap-rnd-bits.sh BITS
set -uo pipefail

bits=${1:?usage: mmap-rnd-bits.sh BITS}
key=${PROC_SYS:-/proc/sys}/vm/mmap_rnd_bits
write=${SYSCTL:-sudo sysctl}
read=${READ:-sudo cat}

die() {
	echo "::error title=vm.mmap_rnd_bits::$*"
	exit 1
}

# shellcheck disable=SC2086 # $read is a command and its arguments
before=$($read "$key" 2>&1) || die "$key cannot be read (kernel $(uname -r), $(getconf PAGESIZE)-byte pages): ${before:-no output}; without it ThreadSanitizer's address layout cannot be set"
echo "mmap_rnd_bits: before: $before"
# shellcheck disable=SC2086 # $write is a command and its arguments
$write -q -w "vm.mmap_rnd_bits=$bits" || die "writing vm.mmap_rnd_bits=$bits was refused (was $before, the kernel's range is in $(dirname "$key")/mmap_rnd_bits: the value may be out of range)"
# shellcheck disable=SC2086 # $read is a command and its arguments
after=$($read "$key") || die "$key cannot be read back"
echo "mmap_rnd_bits: after: $after (wanted $bits)"
[[ $after == "$bits" ]] || die "wrote $bits and read back $after"
