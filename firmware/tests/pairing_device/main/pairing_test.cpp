/* SPDX-License-Identifier: MIT
 * TEST IMAGE ONLY: exposes an ephemeral signing oracle over USB serial.
 * Never include this file in production firmware.
 */
#include <pet/provisioning/pairing_proof.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include <cstdio>
#include <cstring>

using pet::provisioning::PairingProof;

namespace {
void printHex(const uint8_t* bytes, size_t length)
{
    for (size_t i = 0; i < length; ++i) std::printf("%02x", bytes[i]);
    std::printf("\n");
    std::fflush(stdout);
}

int nibble(char c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    return -1;
}
}  // namespace

extern "C" void app_main()
{
    PairingProof proof;
    const int generated = proof.generate();
    std::array<uint8_t, PairingProof::kPublicKeyBytes> public_key{};
    if (generated != 0 || proof.publicKey(public_key) != 0) {
        std::printf("PAIR_ERROR key generation\n");
        return;
    }
    std::printf("PAIR_PUBLIC ");
    printHex(public_key.data(), public_key.size());
    char line[128]{};
    size_t length = 0;
    while (true) {
        const int c = std::getchar();
        if (c == EOF) {
            clearerr(stdin);
            vTaskDelay(pdMS_TO_TICKS(10));
            continue;
        }
        if (c == '\r') continue;
        if (c != '\n') {
            if (length + 1 >= sizeof(line)) {
                std::printf("PAIR_ERROR input too long\n");
                return;
            }
            line[length++] = static_cast<char>(c);
            continue;
        }
        line[length] = 0;
        if (length != 97 || line[32] != ' ') {
            std::printf("PAIR_ERROR expected request id and challenge hex\n");
            return;
        }
        std::array<uint8_t, PairingProof::kChallengeBytes> challenge{};
        for (size_t i = 0; i < challenge.size(); ++i) {
            const int high = nibble(line[33 + i * 2]);
            const int low = nibble(line[34 + i * 2]);
            if (high < 0 || low < 0) {
                std::printf("PAIR_ERROR invalid hex\n");
                return;
            }
            challenge[i] = static_cast<uint8_t>(high * 16 + low);
        }
        std::array<uint8_t, PairingProof::kSignatureCapacity> signature{};
        size_t signature_size = 0;
        const int result = proof.sign(line, 32, challenge, signature, signature_size);
        if (result != 0) {
            std::printf("PAIR_ERROR sign %d\n", result);
            return;
        }
        std::printf("PAIR_SIGNATURE ");
        printHex(signature.data(), signature_size);
        // The test process exits after one signature; it is not a service.
        return;
    }
}
