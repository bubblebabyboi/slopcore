"""Writes the test cases for crypto_lib_test.c: published examples, and random
ones with OpenSSL's answers (through hashlib and the Python package
"cryptography"; zlib for CRC-32). The same count gives the same cases.
Several files share them out, for runs side by side.

  python3 cases.py <number of random cases> <file>...
"""
import hashlib
import hmac
import random
import struct
import sys
import zlib

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

SHA256, SHA384, SHA512, HMAC256, HMAC384, HMAC512, AES, CTR, GCM, CRC32 = range(1, 11)
SHA = {SHA256: "sha256", SHA384: "sha384", SHA512: "sha512"}
cases = []


def h(text):
    return bytes.fromhex(text)


def openssl(op, key, iv, aad, data):
    """(output, tag) of an operation."""
    if op in SHA:
        return hashlib.new(SHA[op], data).digest(), b""
    if op in (HMAC256, HMAC384, HMAC512):
        return hmac.new(key, data, SHA[op - 3]).digest(), b""
    if op == CRC32:
        return struct.pack("<I", zlib.crc32(data)), b""
    if op == GCM:
        out = AESGCM(key).encrypt(iv, data, aad)
        return out[:-16], out[-16:]
    mode = modes.ECB() if op == AES else modes.CTR(iv)
    e = Cipher(algorithms.AES(key), mode).encryptor()
    return e.update(data) + e.finalize(), b""


def case(name, op, key=b"", iv=b"", aad=b"", data=b"", out=None, tag=b""):
    """out (and tag): the published answer, which OpenSSL must confirm."""
    answer = openssl(op, key, iv, aad, data)
    if out is None:
        out, tag = answer
    assert (out, tag) == answer, name
    fields = [key, iv, aad, data, out, tag]
    record = struct.pack("<40s7I", name.encode(), op, *map(len, fields)) + b"".join(fields)
    cases.append(record + bytes(-len(record) % 8))


def published():
    abc448 = b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
    abc896 = (b"abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmn"
              b"hijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu")
    # FIPS 180-4's examples (NIST, "SHA_All.pdf"), and the empty message.
    for op, message, digest in (
        (SHA256, b"", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
        (SHA256, b"abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
        (SHA256, abc448, "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
        (SHA384, b"", "38b060a751ac96384cd9327eb1b1e36a21fdb71114be07434c0cc7bf63f6e1da"
                      "274edebfe76f65fbd51ad2f14898b95b"),
        (SHA384, b"abc", "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed"
                         "8086072ba1e7cc2358baeca134c825a7"),
        (SHA384, abc896, "09330c33f71147e83d192fc782cd1b4753111b173b3b05d22fa08086e3b0f712"
                         "fcc7c71a557e2db966c3e9fa91746039"),
        (SHA512, b"", "cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce"
                      "47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e"),
        (SHA512, b"abc", "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
                         "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"),
        (SHA512, abc896, "8e959b75dae313da8cf4f72814fc143f8f7779c6eb9f7fa17299aeadb6889018"
                         "501d289e4900f7e4331b99dec4b5433ac7d329eeb6dd26545e96e55b874be909"),
    ):
        case("FIPS 180-4 " + SHA[op], op, data=message, out=h(digest))

    # RFC 4231 (test 5 is about truncated MACs).
    long_key = b"\xaa" * 131
    for number, key, message, *macs in (
        (1, b"\x0b" * 20, b"Hi There",
         "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7",
         "afd03944d84895626b0825f4ab46907f15f9dadbe4101ec682aa034c7cebc59c"
         "faea9ea9076ede7f4af152e8b2fa9cb6",
         "87aa7cdea5ef619d4ff0b4241a1d6cb02379f4e2ce4ec2787ad0b30545e17cde"
         "daa833b7d6b8a702038b274eaea3f4e4be9d914eeb61f1702e696c203a126854"),
        (2, b"Jefe", b"what do ya want for nothing?",
         "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
         "af45d2e376484031617f78d2b58a6b1b9c7ef464f5a01b47e42ec3736322445e"
         "8e2240ca5e69e2c78b3239ecfab21649",
         "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea250554"
         "9758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737"),
        (3, b"\xaa" * 20, b"\xdd" * 50,
         "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe",
         "88062608d3e6ad8a0aa2ace014c8a86f0aa635d947ac9febe83ef4e55966144b"
         "2a5ab39dc13814b94e3ab6e101a34f27",
         "fa73b0089d56a284efb0f0756c890be9b1b5dbdd8ee81a3655f83e33b2279d39"
         "bf3e848279a722c806b485a47e67c807b946a337bee8942674278859e13292fb"),
        (4, bytes(range(1, 26)), b"\xcd" * 50,
         "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b",
         "3e8a69b7783c25851933ab6290af6ca77a9981480850009cc5577c6e1f573b4e"
         "6801dd23c4a7d679ccf8a386c674cffb",
         "b0ba465637458c6990e5a8c5f61d4af7e576d97ff94b872de76f8050361ee3db"
         "a91ca5c11aa25eb4d679275cc5788063a5f19741120c4f2de2adebeb10a298dd"),
        (6, long_key, b"Test Using Larger Than Block-Size Key - Hash Key First",
         "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54",
         "4ece084485813e9088d2c63a041bc5b44f9ef1012a2b588f3cd11f05033ac4c6"
         "0c2ef6ab4030fe8296248df163f44952",
         "80b24263c7c1a3ebb71493c1dd7be8b49b46d1f41b4aeec1121b013783f8f352"
         "6b56d037e05f2598bd0fd2215d6a1e5295e64f73f63f0aec8b915a985d786598"),
        (7, long_key, b"This is a test using a larger than block-size key and a larger than "
                      b"block-size data. The key needs to be hashed before being used by the "
                      b"HMAC algorithm.",
         "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2",
         "6617178e941f020d351e2f254e8fd32c602420feb0b8fb9adccebb82461e99c5"
         "a678cc31e799176d3860e6110c46523e",
         "e37b6a775dc87dbaa4dfa9f96e5e3ffddebd71f8867289865df5a32d20cdc944"
         "b6022cac3c4982b10d5eeb55c3e4de15134676fb6de0446065c97440fa8c6a58"),
    ):
        for op, mac in zip((HMAC256, HMAC384, HMAC512), macs):
            case(f"RFC 4231 test {number} {SHA[op - 3]}", op, key=key, data=message, out=h(mac))

    # FIPS 197 appendix C.
    for size, out in ((16, "69c4e0d86a7b0430d8cdb78070b4c55a"),
                      (24, "dda97ca4864cdfe06eaf70a0ec0d7191"),
                      (32, "8ea2b7ca516745bfeafc49904b496089")):
        case(f"FIPS 197 C, AES-{8 * size}", AES, key=bytes(range(size)),
             data=h("00112233445566778899aabbccddeeff"), out=h(out))

    # SP 800-38A F.1 (single blocks) and F.5 (CTR).
    text = h("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51"
             "30c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710")
    for key, blocks, stream in (
        ("2b7e151628aed2a6abf7158809cf4f3c",
         "3ad77bb40d7a3660a89ecaf32466ef97f5d3d58503b9699de785895a96fdbaaf"
         "43b1cd7f598ece23881b00e3ed0306887b0c785e27e8ad3f8223207104725dd4",
         "874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff"
         "5ae4df3edbd5d35e5b4f09020db03eab1e031dda2fbe03d1792170a0f3009cee"),
        ("8e73b0f7da0e6452c810f32b809079e562f8ead2522c6b7b",
         "bd334f1d6e45f25ff712a214571fa5cc974104846d0ad3ad7734ecb3ecee4eef"
         "ef7afd2270e2e60adce0ba2face6444e9a4b41ba738d6c72fb16691603c18e0e",
         "1abc932417521ca24f2b0459fe7e6e0b090339ec0aa6faefd5ccc2c6f4ce8e94"
         "1e36b26bd1ebc670d1bd1d665620abf74f78a7f6d29809585a97daec58c6b050"),
        ("603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4",
         "f3eed1bdb5d2a03c064b5a7e3db181f8591ccb10d410ed26dc5ba74a31362870"
         "b6ed21b99ca6f4f9f153e7b1beafed1d23304b7a39f9f3ff067d8d8f9e24ecc7",
         "601ec313775789a5b7a7f504bbf3d228f443e3ca4d62b59aca84e990cacaf5c5"
         "2b0930daa23de94ce87017ba2d84988ddfc9c58db67aada613c2dd08457941a6"),
    ):
        name = f"AES-{4 * len(key)}"
        for i in range(0, 64, 16):
            case("SP 800-38A F.1 " + name, AES, key=h(key), data=text[i:i + 16],
                 out=h(blocks)[i:i + 16])
        case("SP 800-38A F.5 " + name, CTR, key=h(key),
             iv=h("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"), data=text, out=h(stream))

    # The examples in the GCM specification that McGrew and Viega submitted to
    # NIST, those with 12-byte IVs.
    key = h("feffe9928665731c6d6a8f9467308308" * 2)
    iv = h("cafebabefacedbaddecaf888")
    aad = h("feedfacedeadbeeffeedfacedeadbeefabaddad2")
    text = h("d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
             "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b391aafd255")
    for number, size, *zero_text, out, tag, tag_with_aad in (
        (1, 16, "0388dace60b6a392f328c2b971b2fe78", "58e2fccefa7e3061367f1d57a4e7455a",
         "ab6e47d42cec13bdf53a67b21257bddf",
         "42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e"
         "21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e091473f5985",
         "4d5c2af327cd64a62cf35abd2ba6fab4", "5bc94fbc3221a5db94fae95ae7121a47"),
        (7, 24, "98e7247c07f0fe411c267e4384b0f600", "cd33b28ac773f74ba00ed1f312572435",
         "2ff58d80033927ab8ef4d4587514f0fb",
         "3980ca0b3c00e841eb06fac4872a2757859e1ceaa6efd984628593b40ca1e19c"
         "7d773d00c144c525ac619d18c84a3f4718e2448b2fe324d9ccda2710acade256",
         "9924a7c8587336bfb118024db8674a14", "2519498e80f1478f37ba55bd6d27618c"),
        (13, 32, "cea7403d4d606b6e074ec5d3baf39d18", "530f8afbc74536b9a963b4f1c4cb738b",
         "d0d1c8a799996bf0265b98b5d48ab919",
         "522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa"
         "8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662898015ad",
         "b094dac5d93471bdec1a502270e3cc6c", "76fc6ece0f4e1768cddf8853bb2d551b"),
    ):
        first, empty_tag, first_tag = zero_text
        case(f"GCM spec test {number}", GCM, key=bytes(size), iv=bytes(12), out=b"",
             tag=h(empty_tag))
        case(f"GCM spec test {number + 1}", GCM, key=bytes(size), iv=bytes(12), data=bytes(16),
             out=h(first), tag=h(first_tag))
        case(f"GCM spec test {number + 2}", GCM, key=key[:size], iv=iv, data=text, out=h(out),
             tag=h(tag))
        case(f"GCM spec test {number + 3}", GCM, key=key[:size], iv=iv, aad=aad, data=text[:60],
             out=h(out)[:60], tag=h(tag_with_aad))

    # The check value in the catalogues of CRC algorithms ("CRC-32/ISO-HDLC").
    case("CRC-32 check value", CRC32, data=b"123456789", out=struct.pack("<I", 0xCBF43926))


def chosen(rng):
    """Every length around the block sizes, and counters that carry."""
    for op in (SHA256, SHA384, SHA512):
        for n in range(260):
            case(f"{SHA[op]}, {n} bytes", op, data=rng.randbytes(n))
    for op, block in ((HMAC256, 64), (HMAC384, 128), (HMAC512, 128)):
        for n in (0, 1, block - 1, block, block + 1, 2 * block):
            case(f"hmac {SHA[op - 3]}, {n}-byte key", op, key=rng.randbytes(n),
                 data=rng.randbytes(50))
    for n in range(150):
        size = rng.choice((16, 24, 32))
        case(f"crc32, {n} bytes", CRC32, data=rng.randbytes(n))
        case(f"ctr, {n} bytes", CTR, key=rng.randbytes(size), iv=rng.randbytes(16),
             data=rng.randbytes(n))
        case(f"gcm, {n} bytes", GCM, key=rng.randbytes(size), iv=rng.randbytes(12),
             data=rng.randbytes(n))
        case(f"gcm, {n} bytes of aad", GCM, key=rng.randbytes(size), iv=rng.randbytes(12),
             aad=rng.randbytes(n), data=rng.randbytes(n % 7))
    for back in range(12):
        for bits in (32, 64, 128):
            top = rng.getrandbits(128) >> bits << bits
            iv = top | (1 << bits) - 1 - back
            case(f"ctr, 2^{bits} after {back + 1} blocks", CTR, key=rng.randbytes(16),
                 iv=iv.to_bytes(16, "big"), data=rng.randbytes(170))


def random_case(rng, number):
    op = rng.randrange(SHA256, CRC32 + 1)
    n = 16 if op == AES else rng.randrange(700) if rng.random() < 0.9 else rng.randrange(4097)
    key = b""
    if HMAC256 <= op <= HMAC512:
        key = rng.randbytes(rng.randrange(300))
    elif AES <= op <= GCM:
        key = rng.randbytes(rng.choice((16, 24, 32)))
    iv = rng.randbytes({CTR: 16, GCM: 12}.get(op, 0))
    aad = rng.randbytes(rng.choice((0, 13, 16, rng.randrange(300)))) if op == GCM else b""
    case(f"random case {number}", op, key=key, iv=iv, aad=aad, data=rng.randbytes(n))


if __name__ == "__main__":
    published()
    rng = random.Random(213)
    chosen(rng)
    for i in range(int(sys.argv[1])):
        random_case(rng, i)
    for i, name in enumerate(sys.argv[2:]):
        with open(name, "wb") as f:
            f.write(b"".join(cases[i::len(sys.argv) - 2]) + bytes(72))
    print(f"{len(cases)} cases")
