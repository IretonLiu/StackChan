/* SPDX-License-Identifier: MIT */
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

#include <mbedtls/ecdsa.h>

namespace pet::provisioning {

/** Ephemeral P-256 key for one pairing attempt. Never persist the private key. */
class PairingProof {
public:
    static constexpr size_t kPublicKeyBytes = 65;
    static constexpr size_t kChallengeBytes = 32;
    static constexpr size_t kRequestIdBytes = 32;
    // mbedTLS requires 73 bytes although a P-256 DER signature is at most 72.
    static constexpr size_t kSignatureCapacity = 73;

    PairingProof();
    ~PairingProof();
    PairingProof(const PairingProof&) = delete;
    PairingProof& operator=(const PairingProof&) = delete;

    // Generate once per attempt, with ESP hardware randomness. Returns the
    // mbedTLS error code, zero on success; callers must not ignore failures.
    [[nodiscard]] int generate();
    void clear();
    [[nodiscard]] int publicKey(std::array<uint8_t, kPublicKeyBytes>& out) const;
    [[nodiscard]] int sign(const char* request_id, size_t request_id_size,
                           const std::array<uint8_t, kChallengeBytes>& challenge,
                           std::array<uint8_t, kSignatureCapacity>& signature, size_t& signature_size);

private:
    mbedtls_ecdsa_context key_{};
    bool ready_ = false;
};

}  // namespace pet::provisioning
