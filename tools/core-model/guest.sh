#!/bin/sh
# Runs inside the Debian system that record_qemu.sh boots, as a service, and
# powers off at the end. The first time it installs what is missing. After that
# it runs the programs, always with the same input. `mark N` tells the recorder
# (qemu_trace.cpp) which one starts; 5 is what happens between them.
cd /root/real-programs || exit 1

if [ ! -e ready ]; then
  dpkg -i ./*.deb
  systemctl disable ssh
  for n in 1 2 3 4 5; do
    echo "int main(void) { __asm__(\"slti x0, x0, $n\"); return 0; }" | gcc -x c -o "mark$n" -
  done
  ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519
  install -d -o slop -g slop -m 700 /home/slop/.ssh
  install -o slop -g slop -m 600 /root/.ssh/id_ed25519.pub /home/slop/.ssh/authorized_keys
  sed 's/^/localhost /' /etc/ssh/ssh_host_ed25519_key.pub > /root/.ssh/known_hosts
  cat /usr/lib/python3.13/*.py | head -c 4000000 > text
  touch ready
  echo "REAL PROGRAMS: ready"
  systemctl poweroff
  exit
fi

./mark1
gcc -O2 -o check qemu_slop_check.c -lutil && echo "REAL PROGRAMS: gcc $(wc -c < check)"
./mark5

# Classes, dictionaries, regular expressions, sorting, JSON.
./mark2
python3 - <<'PYTHON'
import collections, json, re

class Word:
    def __init__(self, text):
        self.text, self.count, self.lines = text, 0, set()
    def add(self, line):
        self.count += 1
        self.lines.add(line)

words = {}
with open("text") as f:
    for number, line in enumerate(f):
        if number == 12000:
            break
        for text in re.findall(r"[A-Za-z_]\w*", line):
            if text not in words:
                words[text] = Word(text)
            words[text].add(number)
ranking = sorted(words.values(), key=lambda w: (-w.count, w.text))
packed = json.dumps([{"text": w.text, "lines": sorted(w.lines)} for w in ranking])
lengths = collections.Counter(len(w["text"]) for w in json.loads(packed))
print("REAL PROGRAMS: python", len(words), ranking[0].text, len(packed), lengths.most_common(3))
PYTHON
./mark5

./mark3
gzip -n < text > text.gz && gunzip < text.gz | cmp - text && echo "REAL PROGRAMS: gzip $(wc -c < text.gz)"
./mark5

/usr/sbin/sshd
./mark4
echo "REAL PROGRAMS: ssh $(ssh slop@localhost id -un)"
./mark5
poweroff -f
