// Find exact endpoint names that fail setup on every reference route.
// Subsequent routes are holdouts. A missing name there can also indicate
// that a register was renamed, replicated or removed.
#include <fstream>
#include <iostream>
#include <map>
#include <set>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

using namespace std;
using Pins = set<string>;

static Pins read_pins(const string& path) {
    ifstream in(path);
    Pins pins;
    string line, slack, from, to, extra;
    int levels;
    while (getline(in, line)) {
        istringstream row(line);
        if (!(row >> slack >> from >> to >> levels) || (row >> extra) ||
            levels < 0 || slack.size() < 6 || slack.front() != '-' ||
            slack[slack.size()-4] != '.' ||
            slack.find_first_not_of("0123456789", 1) != slack.size()-4 ||
            slack.find_first_not_of("0123456789", slack.size()-3) != string::npos ||
            slack.find_first_of("123456789") == string::npos || !pins.insert(to).second)
            throw runtime_error("Unexpected row in " + path + " " + line);
    }
    if (!in.eof() || pins.empty() || pins.size() >= 60000)
        throw runtime_error("Missing or incomplete report " + path);
    return pins;
}

// Remove numeric indices only after intersecting full pin names.
static string family(string name) {
    for (size_t pos = 0; (pos = name.find('[', pos)) != string::npos; ) {
        const auto end = name.find_first_not_of("0123456789", pos + 1);
        if (end != string::npos && end > pos + 1 && name[end] == ']')
            name.erase(pos, end + 1 - pos);
        else
            ++pos;
    }
    return name;
}

int main(int argc, char** argv) try {
    if (argc < 3) throw runtime_error("usage: recurring REF... [-- HOLDOUT...]");
    set<string> files;
    vector<Pins> tests;
    map<string, int> observed;
    int references = 0;
    bool holdout = false;
    for (int i = 1; i < argc; ++i) {
        const string path = argv[i];
        if (!holdout && path == "--" && i + 1 < argc) {
            holdout = true;
            continue;
        }
        if (!files.insert(path).second) throw runtime_error("Duplicate input " + path);
        if (holdout) {
            tests.push_back(read_pins(path));
        } else {
            for (const auto& p : read_pins(path)) ++observed[p];
            ++references;
        }
    }
    if (references < 2) throw runtime_error("Need at least two references");

    // Columns are count in all references, count also in all holdouts,
    // then one count per holdout in command line order.
    map<string, vector<int>> rows;
    for (const auto& p : observed) {
        if (p.second != references) continue;
        for (const string& key : {family(p.first), string("TOTAL")}) {
            auto& counts = rows[key];
            counts.resize(2 + tests.size());
            ++counts[0];
            bool every = true;
            for (size_t i = 0; i < tests.size(); ++i) {
                if (tests[i].count(p.first)) ++counts[i+2];
                else every = false;
            }
            if (every) ++counts[1];
        }
    }
    for (const auto& row : rows) {
        cout << row.first;
        for (int count : row.second) cout << '\t' << count;
        cout << '\n';
    }
    return 0;
} catch (const exception& e) {
    cerr << e.what() << '\n';
    return 1;
}
