#include "config.h"

#include <cstdio>
#include <cstdlib>

namespace {
// F2 scalar, RTL cc01d6f5. Freeze these separately from the historic
// design preset. lat=40 is replay_rtl.sh's memory assumption, NOT a
// measurement of external memory at 250 MHz. Override it for other studies.
// Only the near target buffer and small 4 KiB-page TLB are represented.
// Allow one I$ and one D$ refill to overlap. Both use the shared bus.
// lq=window avoids imposing a separate load queue limit.
constexpr char kF2v1[] =
    "width=2 fetch=8 jumps=1 btb=256 btbways=1 btbmiss=3 front=5 fq=32 "
    "pred=ahead4:8192+early indirect=3 returns=8 window=32 iqint=12 iqmem=8 iqmul=3 "
    "lq=32 sq=8 snaps=16 pregs=64 alus=2 branches=1 mems=1 alu=1 load=3 mul=4 recover=3 "
    "misses=2 per_l1=1 cross_line=1 victim=1 pairbranch=1 lag=4 flush=2 split=1 hold=1 turn=2 slow=2 "
    "head=1 csr_head=1 fp=1 utlb=128 clmul=4 clmulbusy=1 sure=1 learn=1 "
    "lat=40 icache=64 iways=8 dcache=32 dways=8 used=1 tlb=32 tlb2=2048 fence=1 "
    "l2ways=8 l2lat=8";
// slop_l2cache joins the two buses without an extra cycle when disabled.
// Retain both identities even though their active cache geometries agree.
const std::string kF2NoL2 = std::string(kF2v1) + " l2=0";
const std::string kF2WithL2 = std::string(kF2v1) + " l2=4096";
// Scalar F2 f79d7c66. Inherit the frozen execution core, then override
// the D-cache, effective latencies and 2 MiB table (docs/CORE_MODEL.md).
const std::string kF2v2WithL2 = kF2WithL2 + " dcache=128 lat=84 l2lat=11 utlb2m=32";
}  // namespace

const std::vector<Preset> kPresets = {
    {"today", "the in-order core of this repository", false, ""},
    {"frost", "the out-of-order core FROST, from its documents", true,
     "pred=tage:1024 returns=16 window=32 iqint=16 iqmem=8 iqmul=4 lq=8 sq=16 snaps=12 "
     "pregs=99 mul=7 pairbranch=0 wholegroup=1 icache=0 dcache=0"},
    {"ooo2", "planned core, 2 lanes (#185)", true, ""},
    {"ooo3", "planned core, 3 lanes (#187)", true,
     "width=3 fetch=16 window=48 iqint=16 iqmem=12 iqmul=4 lq=16 sq=12 snaps=12 pregs=80 "
     "alus=3 mems=2"},
    {"ooo4", "planned core, 4 lanes (#195)", true,
     "width=4 fetch=32 jumps=2 window=64 iqint=16 iqmem=16 iqmul=4 lq=16 sq=16 snaps=12 "
     "pregs=96 alus=4 branches=2 mems=2"},
    {"design", "the core of docs/OOO_DESIGN.md, 2 lanes", true,
     "pred=ahead4:8192+early indirect=3 iqmul=3 lq=32 snaps=16 misses=1 victim=1 lag=4 flush=2 split=1 "
     "hold=1 turn=2 slow=2 head=1 fp=1 utlb=64 clmul=5 clmulbusy=4 sure=1 learn=1"},
    {"f2-v1", "two-lane scalar F2 replay, no L2 hardware", true, kF2NoL2.c_str()},
    {"f2-v1-bypass", "two-lane scalar F2 replay, 4 MiB L2 bypassed", true, kF2NoL2.c_str()},
    {"f2-v1-l2", "two-lane scalar F2 replay, 4 MiB L2 enabled", true, kF2WithL2.c_str()},
    {"f2-v2-l2", "250 MHz scalar F2 replay, 128 KiB D-cache, 4 MiB tree-PLRU L2", true,
     kF2v2WithL2.c_str(), true},
};

std::map<std::string, Option> Options(Config* c) {
  PredictorConfig* p = c->ooo ? &c->out.pred : &c->in.pred;
  MemoryConfig* m = c->ooo ? &c->out.mem : &c->in.mem;
  const int small = c->ooo ? 0 : 1;
  std::map<std::string, Option> all = {
      {"indirect", {&p->indirect, 0}}, {"returns", {&p->returns, 1}},
      {"icache", {&m->icache, small}}, {"iways", {&m->iways, 1}},
      {"dcache", {&m->dcache, small}}, {"dways", {&m->dways, 1}}, {"used", {&m->used, 0}},
      {"lat", {&m->lat, 1}},           {"tlb", {&m->tlb, 0}},
      {"tlb2", {&m->tlb2, 0}},         {"fence", {&m->fence, 0}},
      {"l2", {&m->l2, 0}},             {"l2ways", {&m->l2ways, 1}},
      {"l2lat", {&m->l2lat, 1}},
  };
  InOrderConfig* i = &c->in;
  OooConfig* o = &c->out;
  const std::map<std::string, Option> in_order = {
      {"lanes", {&i->lanes, 1}}, {"btb", {&i->btb, 1}},   {"queue", {&i->queue, 2}},
      {"front", {&i->front, 0}}, {"load", {&i->load, 2}}, {"mul", {&i->mul, 1}},
      {"mulh", {&i->mulh, 1}},   {"victim", {&i->victim, 0}},
      {"btbways", {&i->btbways, 1}}, {"btbkeep", {&i->btbkeep, 0}},
  };
  const std::map<std::string, Option> out_of_order = {
      {"width", {&o->width, 1}},           {"fetch", {&o->fetch, 4}},
      {"jumps", {&o->jumps, 1}},           {"btb", {&o->btb, 1}},
      {"btbmiss", {&o->btbmiss, 1}},       {"front", {&o->front, 1}},
      {"fq", {&o->fq, 1}},                 {"window", {&o->window, 1}},
      {"iqint", {&o->iqint, 1}},           {"iqmem", {&o->iqmem, 1}},
      {"iqmul", {&o->iqmul, 1}},           {"lq", {&o->lq, 1}},
      {"sq", {&o->sq, 1}},                 {"snaps", {&o->snaps, 1}},
      {"pregs", {&o->pregs, 33}},          {"alus", {&o->alus, 1}},
      {"branches", {&o->branches, 1}},     {"mems", {&o->mems, 1}},
      {"alu", {&o->alu, 1}},               {"load", {&o->load, 1}},
      {"mul", {&o->mul, 1}},               {"recover", {&o->recover, 1}},
      {"misses", {&o->misses, 1}},         {"victim", {&o->victim, 0}},
      {"per_l1", {&o->per_l1, 0}},         {"cross_line", {&o->cross_line, 0}},
      {"pairbranch", {&o->pairbranch, 0}},
      {"wholegroup", {&o->wholegroup, 0}}, {"guessstores", {&o->guessstores, 0}},
      {"halves", {&o->halves, 0}},         {"early", {&o->early, 0}},
      {"plantbug", {&o->plantbug, 0}},     {"lag", {&o->lag, 0}},
      {"flush", {&o->flush, 0}},           {"split", {&o->split, 0}},
      {"hold", {&o->hold, 0}},             {"slow", {&o->slow, 0}},
      {"head", {&o->head, 0}},             {"fp", {&o->fp, 0}},
      {"csr_head", {&o->csr_head, 0}},
      {"utlb", {&o->utlb, 0}},             {"clmul", {&o->clmul, 0}},
      {"utlb2m", {&o->utlb2m, 0}},
      {"clmulbusy", {&o->clmulbusy, 1}},   {"blocking", {&o->blocking, 0}},
      {"sure", {&o->sure, 0}},             {"learn", {&o->learn, 0}},
      {"turn", {&o->turn, 0}},             {"btbways", {&o->btbways, 1}},
  };
  const auto& own = c->ooo ? out_of_order : in_order;
  all.insert(own.begin(), own.end());
  return all;
}

void Fail(const std::string& why) {
  std::fprintf(stderr, "core-model: %s\n", why.c_str());
  std::exit(2);
}

void Set(Config* c, const std::string& key, const std::string& value) {
  if (key == "pred") {
    (c->ooo ? c->out.pred : c->in.pred).direction = value;
    return;
  }
  const auto options = Options(c);
  const auto it = options.find(key);
  if (it == options.end()) {
    std::string names = "pred";
    for (const auto& o : options) names += " " + o.first;
    Fail("no option " + key + "; there are: " + names);
  }
  char* end;
  const long v = std::strtol(value.c_str(), &end, 10);
  if (value.empty() || *end || v < it->second.least || v > 1 << 20)
    Fail("bad value " + key + "=" + value + ", at least " + std::to_string(it->second.least));
  if (key == "l2ways" && c->out.tree_l2 && v != TreeL2::kWays)
    Fail("F2 tree PLRU requires l2ways=8");
  *it->second.value = int(v);
}

std::vector<std::string> Split(const std::string& s, char at) {
  std::vector<std::string> parts;
  size_t from = 0;
  for (size_t to; (to = s.find(at, from)) != std::string::npos; from = to + 1)
    parts.push_back(s.substr(from, to - from));
  parts.push_back(s.substr(from));
  return parts;
}

Config FromPreset(const std::string& name) {
  for (const Preset& p : kPresets) {
    if (name != p.name) continue;
    Config c;
    c.label = name;
    c.ooo = p.ooo;
    c.out.tree_l2 = p.tree_l2;
    if (*p.options)
      for (const std::string& o : Split(p.options, ' '))
        Set(&c, o.substr(0, o.find('=')), o.substr(o.find('=') + 1));
    return c;
  }
  Fail("no preset " + name);
}

int ShowPreset(const std::string& name) {
  Config c = FromPreset(name);
  const auto& pred = c.ooo ? c.out.pred : c.in.pred;
  std::printf("preset=%s\ncore=%s\npred=%s\n", name.c_str(), c.ooo ? "ooo" : "inorder",
              pred.direction.c_str());
  for (const auto& [key, option] : Options(&c))
    std::printf("%s=%d\n", key.c_str(), *option.value);
  if (c.out.tree_l2) std::printf("l2_policy=tree-plru\n");
  return 0;
}

Result Run(const Trace& t, const Config& c) {
  return c.ooo ? RunOoo(t, c.out) : RunInOrder(t, c.in);
}
