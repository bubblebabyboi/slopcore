#!/usr/bin/env bash
# ccache for Verilator's makefiles on GitHub, as OBJCACHE (.github/actions/build-cache).
#
# Verilator precompiles the header of a simulator twice, about 80 MB each time. ccache would
# keep that, nine tenths of a cache. Here it stays out: the hash of what the header says, in
# X.gch.sum, stands for it (CCACHE_PCH_EXTSUM), and it is only compiled when a file that
# includes it is not in the cache.
set -euo pipefail

if [ -z "${CI_CCACHE_INSIDE-}" ]; then
  out=${!#}
  if [[ "$out" == *.gch ]]; then
    "${@:1:$#-2}" -E -dD -o "$out.i"  # -dD: the macros, too
    sha256sum < "$out.i" > "$out.sum"
    rm "$out.i"
    printf '%q ' "${@:1:$#-1}" > "$out.command"
    touch "$out"
    exit
  fi
  self=$(realpath "$0")
  export CI_CCACHE_INSIDE=1 CCACHE_PCH_EXTSUM=1 CCACHE_PREFIX="$self" CCACHE_PREFIX_CPP="$self"
  exec ccache "$@"
fi

# ccache calls this in place of the compiler: a file is not in the cache.
last=
for word; do
  if [ "$last" = -include ] && [ -e "$word.gch.command" ]; then
    (
      flock 9
      if [ -e "$word.gch.command" ]; then
        eval "$(cat "$word.gch.command") $word.gch.new"
        touch -r "$word.gch.sum" "$word.gch.new"  # ccache distrusts what is newer than its start
        mv "$word.gch.new" "$word.gch"
        rm "$word.gch.command"
      fi
    ) 9> "$word.gch.lock"
  fi
  last=$word
done
exec "$@"
