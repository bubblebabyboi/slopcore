# Profile the worst setup path to each endpoint in a specific launch group.
BEGIN { FS="\t"; OFS=FS }
function fail(msg){print FILENAME, FNR, msg >"/dev/stderr";bad=1;exit 1}
function note(label, ps) {
    if (!n[label] || ps<low[label]) {
        low[label]=ps;start[label]=$2;endpin[label]=$3;levels[label]=$4
    }
    n[label]++
    if (ps<0) {shortfall[label]++;tns[label]+=ps}
    if (ps<417) at300[label]++
    if (ps<647) at322[label]++
}
{
    if (NF!=4 || $1!~/^-?[0-9]+[.][0-9][0-9][0-9]$/ || $4!~/^[0-9]+$/ || found[$3]++) fail("bad timing row")
    ps=sprintf("%.0f",1000*$1)+0
    note(group,ps)
    if (group=="reply" && $3~/\/u_amo\/res_pa_q_reg/) note("reserve",ps)
    if (group=="reply" && $3~/\/report_o_reg/) note("report",ps)
    if (group=="ingress" && $3~/\/CE$/) note("buffer-CE",ps)
    if (group=="refill" && $3~/\/CE$/) note("TLB-CE",ps)
    if (group=="privilege" && $3~/whole_q_reg/) note("priv-whole",ps)
    if (group=="privilege" && $3~/g_port.*b_q_reg/) note("priv-table",ps)
    if (group=="privilege" && $3~/a_q_reg/) note("priv-address",ps)
    if (group=="protection" && $3~/whole_q_reg/) note("all-whole",ps)
    if (group=="protection" && $3~/g_port.*b_q_reg/) note("all-table",ps)
    if (group~/^(translation|walker|instruction|control|flush|effect)$/ && $3~/\/CE$/) note(group "-CE",ps)
}
END{
    if (bad) exit 1
    if (!NR || (group!="budget" && NR>=(group~/^(protection|translation)$/?20000:10000)) || NR>=250000) fail("empty or truncated selection")
    for (g in n) print trial,g,n[g],low[g],shortfall[g]+0,tns[g]+0,at300[g]+0,at322[g]+0,levels[g],start[g],endpin[g]
}
