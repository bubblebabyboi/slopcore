# F2 implementation records

The input commits identify local measurement snapshots assembled from
the component commits in the [experiment notes](README.md). Each block
gives the Git tree IDs for the two source directories and the SHA-256
digests of the post-optimization checkpoint, implementation Tcl and
routed checkpoint. The placement experiments use the identical post-opt
checkpoint as the baseline. These checkpoints failed setup and were
never packaged for the board.

## base2

```text
snapshot  8bc5d2b61a1342261a23af282a779957eba898b5
rtl       7f517d3e226bee42971afff99761d62478c11946
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  aa8d1fd4ba2d7c0c73d4c822184faf20c3e67cbdd503f38a3edd25adba25ceea
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     b2599af69863f939f1b1db6b5829d3647bdae4a53f693346c08bd27596185b69
```

## mmu2

```text
snapshot  e3004149a6904d79b8d7d93542b88cd53a8df414
rtl       ce757e0809c8ba8fc1128c97ebebb0bf5ca051b0
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  660538199d8d39479703214af439557f89845ecced622239083bd19fdff26ceb
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     6844200132933520cbc386830fd460ba1f327ef3e6025592e4cf7fba77805275
```

## cache

```text
snapshot  3710e690511b8a7777af933e275e535770d01d2a
rtl       da4d9a8c9c38749d7c4df82db22caf20d5194b63
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  4411847f4851b2e9114deac153e8fa9bf6e46bd8a8e88ae1b605bf4328d7410f
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     aaad9a412fa8111dd7ced715652da30cd6e3e2208bea25f732726e4f8cc06a18
```

## mmu-cache

```text
snapshot  e219744f7b30f9918623a2ff47deeef68a9264aa
rtl       797d268585dd2614963995f5ab04f1e705dbe109
fpga      21e4a08242b3ec07f8f7590dcba0480d6342548c
post_opt  3015c2a59f4a534cea03069f841708f5e5d8282ace0e26b69a89507055978bc6
Tcl       192a306c8fb53a15874352b2b10b647725ba963d508ff338fecb135ad6ff634a
route     810d7b2469173584c2941955451389d9f9d32b2e8a244e63507462a285ad405a
```

## place

```text
snapshot  755a617cdb76596b91c02b957cd167de961d856b
rtl       7f517d3e226bee42971afff99761d62478c11946
fpga      e88bb599829a758af7bb51bf6d0a40436dddbdfa
post_opt  aa8d1fd4ba2d7c0c73d4c822184faf20c3e67cbdd503f38a3edd25adba25ceea
Tcl       98c86e897424a8db27b1d981c9e72b41537c5de83a6fd4fe5eff4453cdc0d954
route     914d810b72794d452eb8004f8a34fc8df8a5ed73085a6fa3fd3281166bd96c7c
```

## fanout

```text
snapshot  755a617cdb76596b91c02b957cd167de961d856b
rtl       7f517d3e226bee42971afff99761d62478c11946
fpga      e88bb599829a758af7bb51bf6d0a40436dddbdfa
post_opt  aa8d1fd4ba2d7c0c73d4c822184faf20c3e67cbdd503f38a3edd25adba25ceea
Tcl       b84d1193e15516ce2febf88533a765ba52e1a263db594a286cf2371c150aeaeb
route     27be66e86d620f71644cb9d4361f1b6acb5d5b25dc7105c2c8e4b46206c65531
```
