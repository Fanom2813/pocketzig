// What the processor can do beyond what the program is built for.
#include <stddef.h>
#include <stdint.h>

#if defined(__x86_64__)
#include <cpuid.h>
#include <immintrin.h>
#include <unistd.h>

static int has_sha;

static uint64_t enabled_registers(void)
{
    uint32_t low, high;
    __asm__("xgetbv" : "=a"(low), "=d"(high) : "c"(0));
    return ((uint64_t)high << 32) | low;
}

// Runs before the rest of the program, which would only say "Illegal instruction" on a processor that is too old.
__attribute__((constructor(101), target("no-avx,no-avx2,no-bmi,no-bmi2"))) static void look(void)
{
    uint32_t a, b = 0, c = 0, d, b7 = 0, c7, d7;
    __get_cpuid(1, &a, &b, &c, &d);
    __get_cpuid_count(7, 0, &a, &b7, &c7, &d7);
    has_sha = (b7 & bit_SHA) != 0 && (c & bit_SSE4_1) != 0;
#if defined(__AVX2__) && defined(__AES__) && defined(__PCLMUL__)
    const int avx = (c & bit_OSXSAVE) && (enabled_registers() & 6) == 6;
    if (!avx || !(b7 & bit_AVX2) || !(b7 & bit_BMI2) || !(c & bit_FMA) || !(c & bit_AES) || !(c & bit_PCLMUL)) {
        static const char text[] = "This build of PocketZig needs a processor with AVX2 and AES (Intel since 2013, AMD since 2015).\n";
        if (write(2, text, sizeof text - 1)) {}
        _exit(1);
    }
#endif
}

static const uint32_t constants[64] __attribute__((aligned(16))) = {
    0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5, 0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
    0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3, 0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
    0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC, 0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
    0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7, 0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
    0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13, 0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
    0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3, 0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
    0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5, 0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
    0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208, 0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2,
};

__attribute__((target("sha,sse4.1"))) static void sha256(uint32_t state[8], const uint8_t *data, size_t blocks)
{
    const __m128i swap = _mm_set_epi64x(0x0c0d0e0f08090a0bLL, 0x0405060700010203LL);
    __m128i x = _mm_set_epi32(state[0], state[1], state[4], state[5]);
    __m128i y = _mm_set_epi32(state[2], state[3], state[6], state[7]);
    for (; blocks > 0; blocks--, data += 64) {
        const __m128i x_before = x, y_before = y;
        __m128i w[4];
        for (int i = 0; i < 4; i++) w[i] = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(data + 16 * i)), swap);
        for (int i = 0; i < 16; i++) {
            __m128i words = w[i % 4];
            if (i >= 4) {
                const __m128i last = w[(i + 3) % 4];
                words = _mm_add_epi32(_mm_sha256msg1_epu32(words, w[(i + 1) % 4]), _mm_alignr_epi8(last, w[(i + 2) % 4], 4));
                words = w[i % 4] = _mm_sha256msg2_epu32(words, last);
            }
            words = _mm_add_epi32(words, _mm_load_si128((const __m128i *)&constants[4 * i]));
            y = _mm_sha256rnds2_epu32(y, x, words);
            x = _mm_sha256rnds2_epu32(x, y, _mm_shuffle_epi32(words, 0x0E));
        }
        x = _mm_add_epi32(x, x_before);
        y = _mm_add_epi32(y, y_before);
    }
    state[0] = _mm_extract_epi32(x, 3); state[1] = _mm_extract_epi32(x, 2);
    state[4] = _mm_extract_epi32(x, 1); state[5] = _mm_extract_epi32(x, 0);
    state[2] = _mm_extract_epi32(y, 3); state[3] = _mm_extract_epi32(y, 2);
    state[6] = _mm_extract_epi32(y, 1); state[7] = _mm_extract_epi32(y, 0);
}

_Bool pz_sha256(uint32_t state[8], const uint8_t *data, size_t blocks)
{
    if (!has_sha) return 0;
    sha256(state, data, blocks);
    return 1;
}
#else
_Bool pz_sha256(uint32_t state[8], const uint8_t *data, size_t blocks)
{
    (void)state, (void)data, (void)blocks;
    return 0;
}
#endif

// strcspn for the LIKE of SQLite, which looks for the first letter of the pattern in both cases with it.
#if defined(__AVX2__)
__attribute__((no_sanitize("address"))) size_t pz_strcspn(const char *text, const char *stop)
{
    if (stop[0] == 0 || (stop[1] != 0 && stop[2] != 0)) {
        size_t n = 0;
        for (; text[n] != 0; n++)
            for (const char *s = stop; *s != 0; s++)
                if (*s == text[n]) return n;
        return n;
    }
    const __m256i zero = _mm256_setzero_si256();
    const __m256i a = _mm256_set1_epi8(stop[0]), b = _mm256_set1_epi8(stop[1] != 0 ? stop[1] : stop[0]);
    // Whole blocks at multiples of 32 are in one page of memory, so what is read beside the text is there.
    const size_t before = (uintptr_t)text % 32;
    const char *block = text - before;
    for (unsigned skip = (unsigned)before;; skip = 0, block += 32) {
        const __m256i bytes = _mm256_load_si256((const __m256i *)block);
        const __m256i found = _mm256_or_si256(_mm256_cmpeq_epi8(bytes, zero), _mm256_or_si256(_mm256_cmpeq_epi8(bytes, a), _mm256_cmpeq_epi8(bytes, b)));
        const uint32_t mask = (uint32_t)_mm256_movemask_epi8(found) >> skip << skip;
        if (mask != 0) return (size_t)(block + __builtin_ctz(mask) - text);
    }
}
#else
#include <string.h>
size_t pz_strcspn(const char *text, const char *stop)
{
    return strcspn(text, stop);
}
#endif
