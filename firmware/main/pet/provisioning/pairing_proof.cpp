/* SPDX-License-Identifier: MIT */
#include "pairing_proof.h"

#include <esp_random.h>
#include <mbedtls/sha256.h>

#include <cstring>

namespace pet::provisioning {
namespace {
constexpr char kDomain[] = "kiwi-pairing-v1";

int randomBytes(void*, unsigned char* buffer, size_t size)
{
    esp_fill_random(buffer, size);
    return 0;
}
}  // namespace

PairingProof::PairingProof()
{
    mbedtls_ecdsa_init(&key_);
}

PairingProof::~PairingProof()
{
    mbedtls_ecdsa_free(&key_);
}

void PairingProof::clear()
{
    mbedtls_ecdsa_free(&key_);
    mbedtls_ecdsa_init(&key_);
    ready_ = false;
}

int PairingProof::generate()
{
    clear();
    const int result = mbedtls_ecdsa_genkey(&key_, MBEDTLS_ECP_DP_SECP256R1, randomBytes, nullptr);
    ready_ = result == 0;
    return result;
}

int PairingProof::publicKey(std::array<uint8_t, kPublicKeyBytes>& out) const
{
    if (!ready_) return MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
    size_t length = 0;
    const int result = mbedtls_ecp_point_write_binary(&key_.MBEDTLS_PRIVATE(grp), &key_.MBEDTLS_PRIVATE(Q),
                                                       MBEDTLS_ECP_PF_UNCOMPRESSED, &length, out.data(), out.size());
    if (result != 0) return result;
    return length == out.size() ? 0 : MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
}

int PairingProof::sign(const char* request_id, size_t request_id_size,
                       const std::array<uint8_t, kChallengeBytes>& challenge,
                       std::array<uint8_t, kSignatureCapacity>& signature, size_t& signature_size)
{
    signature_size = 0;
    if (!ready_ || request_id == nullptr || request_id_size != kRequestIdBytes)
        return MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
    for (size_t i = 0; i < request_id_size; ++i) {
        const char c = request_id[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_'))
            return MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
    }
    std::array<uint8_t, kPublicKeyBytes> public_key{};
    int result = publicKey(public_key);
    if (result != 0) return result;
    // Domain includes its terminating NUL, matching the server contract.
    std::array<uint8_t, sizeof(kDomain) + kRequestIdBytes + kChallengeBytes + kPublicKeyBytes> message{};
    size_t offset = 0;
    std::memcpy(message.data() + offset, kDomain, sizeof(kDomain));
    offset += sizeof(kDomain);
    std::memcpy(message.data() + offset, request_id, request_id_size);
    offset += request_id_size;
    std::memcpy(message.data() + offset, challenge.data(), challenge.size());
    offset += challenge.size();
    std::memcpy(message.data() + offset, public_key.data(), public_key.size());
    std::array<uint8_t, 32> hash{};
    result = mbedtls_sha256(message.data(), message.size(), hash.data(), 0);
    if (result != 0) return result;
    return mbedtls_ecdsa_write_signature(&key_, MBEDTLS_MD_SHA256, hash.data(), hash.size(), signature.data(),
                                         signature.size(), &signature_size, randomBytes, nullptr);
}

}  // namespace pet::provisioning
