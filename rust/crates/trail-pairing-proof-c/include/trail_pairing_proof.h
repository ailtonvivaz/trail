// The device's half of the nearby pairing proof (rust/crates/trail-pairing-proof).
#ifndef TRAIL_PAIRING_PROOF_H
#define TRAIL_PAIRING_PROOF_H

#include <stddef.h>
#include <stdint.h>

// The bytes each function writes.
#define TRAIL_PAIRING_PROOF_START_LENGTH 96
#define TRAIL_PAIRING_PROOF_LENGTH 64

#define TRAIL_PAIRING_PROOF_OK 0
// The computer does not know the digits, or sees another connection, key, request or attempt.
#define TRAIL_PAIRING_PROOF_MISMATCH 1
// Not a message of this protocol, or not six digits.
#define TRAIL_PAIRING_PROOF_MALFORMED 2
// The system gave no random bytes.
#define TRAIL_PAIRING_PROOF_FAILED 3

typedef struct TrailPairingProofAttempt TrailPairingProofAttempt;

// The name both sides give this proof. Never freed.
const char *_Nonnull trail_pairing_proof_name(void);

// Starts an attempt. On success the caller owns `attempt` until it checks or frees it.
int32_t trail_pairing_proof_start(const uint8_t *_Nullable code, size_t code_length, uint8_t *_Nullable message,
                                  TrailPairingProofAttempt *_Nullable *_Nullable attempt);

// Checks the computer's answer and writes the device's proof. Takes the attempt back, whatever the result.
// The fingerprint and the key hash are 32 bytes each.
int32_t trail_pairing_proof_check(TrailPairingProofAttempt *_Nullable attempt,
                                  const uint8_t *_Nullable authority_fingerprint,
                                  const uint8_t *_Nullable device_key_hash, const uint8_t *_Nullable request_id,
                                  size_t request_id_length, uint64_t number, const uint8_t *_Nullable answer,
                                  size_t answer_length, uint8_t *_Nullable proof);

// Gives back an attempt that will not be checked.
void trail_pairing_proof_free(TrailPairingProofAttempt *_Nullable attempt);

#endif
