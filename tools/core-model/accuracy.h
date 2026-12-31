#ifndef SLOP_CORE_MODEL_ACCURACY_H_
#define SLOP_CORE_MODEL_ACCURACY_H_

#include "config.h"

// One .trc.gz and .log from replay_rtl.sh per prefix.
int Accuracy(const Config& c, const std::vector<std::string>& prefixes);
int CompareL2(const std::string& root, const std::vector<std::string>& names);

#endif
