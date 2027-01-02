# Which pins missed setup in all 17 implementations?

**414 destination pins missed in every run.** These are exact pin
names common to the [first 13 routes](implementation.md) and the
[four follow-ups](focus.md), before any additional post-route passes.
Each build used the AWS F2 Shell at 3.750 ns. The five largest families
account for 302 of the 414 pins.

| Repeated destination | Pin | Count | Question to test |
|---|---|---:|---|
| L2 incoming line buffer | CE | 109 | Can the preceding beat's registered validity decide when to shift the lower words? |
| Execution operands | D | 79 | Can the register-zero rule move ahead of the final bypass mux? |
| Atomic reservation address | CE | 49 | Can address capture be separated from activating a reservation? |
| Registered data translation, physical page | D | 39 | Can the preceding memory request decide the VPN selector one cycle earlier? |
| Memory queue store bookkeeping | R | 26 | Which inputs to the reset control arrive last? |

This intersection identifies where to spend the next design effort.
A bit can miss from a different source on each route. A register that
is renamed, replicated or removed will disappear from the intersection
even if the corresponding operation is still slow. Check the whole
design and all launches into a family before attributing an improvement.

## What feeds the first four groups?

Count one worst path to each of those pins on each of the 17 routes.
The numbers below are pin observations across builds, not independent
workload samples. More than one path may share a net.

* 1,674 of the 1,853 L2 enables start in the data cache. Both line
  traffic and the side port reach that buffer. Alternating gaps and
  the final beat are the critical checks for any change in shift order.
* 990 of the 1,343 operand observations start in store forwarding (499)
  or the D-cache (491). Keep the
  load hit check and the recovery behavior unchanged when simplifying
  the data mux.
* 717 of the 833 reservation observations start at `u_pages/pa_q`.
  Check failed store-conditionals and reservation cancellation if
  moving the address capture.
* 525 of the 663 translation observations start in the memory unit's
  `ask_q` fields. The virtual page for the next lookup is selected
  before the MMU picks a physical address. Changing refill enables
  alone leaves that selection in place.

## Reproduce the intersection

Use [recurring.cpp](recurring.cpp) with the original `route.fail.tsv`
tables. Supply each route once. These tables contain slack in ns,
launch pin, destination pin and logic depth. A row is the worst setup
path to one failing pin in the core clock domain. Check each file's
count against the timing report before comparing it.

```sh
c++ -O2 -std=c++17 -Wall -Wextra -Werror recurring.cpp -o recurring
./recurring first13/*/route.fail.tsv next4/*/route.fail.tsv -- later/*/route.fail.tsv
```

The first two numeric columns count exact pins late in all references
and in all routes including the optional later builds. Subsequent
columns count how many reference pins remained late in each later build
in argument order. Grouping strips numeric indices only after matching
the full destination name, including the pin type.
