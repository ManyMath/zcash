use super::{
    parse_network_type_label, read_full_transaction, staged_regtest, ufvk_for_network_type,
};
use serde_json::{json, Value};
use std::collections::HashMap;
use zcash_client_backend::decrypt_transaction;
use zcash_keys::keys::UnifiedFullViewingKey;
use zcash_primitives::transaction::Transaction;
use zcash_protocol::consensus::{BlockHeight, MainNetwork, NetworkType, Parameters, TestNetwork};
use zcash_protocol::value::Zatoshis;

const MEMO_READ_VERSION: u64 = 1;

type MemoError = (String, String);

fn err(category: &str, message: &str) -> MemoError {
    (category.to_string(), message.to_string())
}

/// The memo of one output of a transaction, if the key opens it.
pub fn read_note_memo_json(request: &Value) -> Result<Value, MemoError> {
    let (network, activation) = parse_envelope(request)?;

    let pool = request
        .get("pool")
        .and_then(Value::as_str)
        .ok_or_else(|| err("invalid_request", "pool must be a string"))?;
    if !matches!(pool, "sapling" | "orchard" | "ironwood") {
        return Err(err(
            "invalid_pool",
            "pool must be 'sapling', 'orchard', or 'ironwood'",
        ));
    }

    let output_index = request
        .get("output_index")
        .and_then(Value::as_u64)
        .ok_or_else(|| {
            err(
                "invalid_request",
                "output_index must be a non-negative integer",
            )
        })? as usize;

    let outputs = decrypt(request, network, activation)?;
    Ok(
        match outputs
            .iter()
            .find(|output| output.pool == pool && output.index == output_index)
        {
            Some(output) => output.to_json(),
            None => json!({
                "outcome": "not_for_this_key",
                "pool": pool,
                "output_index": output_index,
            }),
        },
    )
}

/// The memos of every output of a transaction that the key opens, from one
/// decryption of it: in `outputs`, each as [read_note_memo_json] gives it,
/// the Sapling outputs first, then the Orchard and the Ironwood actions, each
/// pool's in the order of the transaction.
pub fn read_transaction_memos_json(request: &Value) -> Result<Value, MemoError> {
    let (network, activation) = parse_envelope(request)?;
    let outputs = decrypt(request, network, activation)?;
    Ok(json!({
        "outputs": outputs.iter().map(DecryptedOutput::to_json).collect::<Vec<_>>(),
    }))
}

/// The network and the regtest NU6.3 activation height of a request, after
/// its version.
fn parse_envelope(request: &Value) -> Result<(NetworkType, Option<u32>), MemoError> {
    if !request.is_object() {
        return Err(err("invalid_request", "request must be a JSON object"));
    }
    if let Some(version) = request.get("memo_read_version") {
        match version.as_u64() {
            Some(v) if v == MEMO_READ_VERSION => {}
            _ => {
                return Err(err(
                    "unsupported_memo_read_version",
                    "memo_read_version must be 1",
                ))
            }
        }
    }

    let network_label = request
        .get("network")
        .and_then(Value::as_str)
        .ok_or_else(|| err("invalid_request", "network must be a string"))?;
    let network = parse_network_type_label(network_label).ok_or_else(|| {
        err(
            "unsupported_network",
            "network must be 'main', 'test', or 'regtest'",
        )
    })?;

    let activation = match request.get("regtest_nu63_activation_height") {
        None => None,
        Some(v) => {
            if network != NetworkType::Regtest {
                return Err(err(
                    "unsupported_activation_override",
                    "regtest_nu63_activation_height applies to regtest only; on \
                         mainnet and testnet the NU6.3 activation height is consensus",
                ));
            }
            Some(
                v.as_u64()
                    .filter(|h| *h > 0 && *h <= u64::from(u32::MAX))
                    .ok_or_else(|| {
                        err(
                            "invalid_height",
                            "regtest_nu63_activation_height is out of range",
                        )
                    })? as u32,
            )
        }
    };
    Ok((network, activation))
}

/// The outputs of the request's transaction that its key opens.
fn decrypt(
    request: &Value,
    network: NetworkType,
    activation: Option<u32>,
) -> Result<Vec<DecryptedOutput>, MemoError> {
    let mined_height = match request.get("mined_height") {
        None => None,
        Some(v) => Some(BlockHeight::from_u32(
            v.as_u64()
                .filter(|h| *h <= u64::from(u32::MAX))
                .ok_or_else(|| err("invalid_height", "mined_height is out of range"))?
                as u32,
        )),
    };

    let transaction_hex = request
        .get("transaction")
        .and_then(Value::as_str)
        .ok_or_else(|| err("invalid_request", "transaction must be a hex string"))?;
    let bytes = hex::decode(transaction_hex.trim())
        .map_err(|_| err("invalid_transaction", "transaction is not valid hex"))?;
    let tx = read_full_transaction(&bytes)
        .map_err(|_| err("invalid_transaction", "transaction could not be read"))?;

    let ufvk_raw = request
        .get("ufvk")
        .and_then(Value::as_str)
        .ok_or_else(|| err("invalid_request", "ufvk must be a string"))?;
    let ufvk = ufvor_network(ufvk_raw, network)
        .ok_or_else(|| err("invalid_ufvk", "invalid UFVK for network"))?;

    Ok(match network {
        NetworkType::Main => decrypt_outputs(&MainNetwork, ufvk, &tx, mined_height),
        NetworkType::Test => decrypt_outputs(&TestNetwork, ufvk, &tx, mined_height),
        NetworkType::Regtest => {
            decrypt_outputs(&staged_regtest::params(activation), ufvk, &tx, mined_height)
        }
    })
}

fn ufvor_network(key: &str, network: NetworkType) -> Option<UnifiedFullViewingKey> {
    ufvk_for_network_type(super::normalize_ufvk(key).as_str(), network)
}

/// An output a key opens: paid to it, or encrypted to its outgoing viewing
/// key.
struct DecryptedOutput {
    pool: &'static str,
    index: usize,
    value_zatoshis: u64,
    memo: Vec<u8>,
}

impl DecryptedOutput {
    fn to_json(&self) -> Value {
        let empty = is_empty_memo(&self.memo);
        json!({
            "outcome": "decrypted",
            "pool": self.pool,
            "output_index": self.index,
            "value_zatoshis": self.value_zatoshis,
            "is_empty_memo": empty,
            "memo": if empty { Value::Null } else { json!(hex::encode(&self.memo)) },
        })
    }
}

fn decrypt_outputs<P: Parameters>(
    params: &P,
    ufvk: UnifiedFullViewingKey,
    tx: &Transaction,
    mined_height: Option<BlockHeight>,
) -> Vec<DecryptedOutput> {
    let mut ufvks = HashMap::new();
    ufvks.insert(0u32, ufvk);
    let decrypted = decrypt_transaction(params, mined_height, None, tx, &ufvks);

    let sapling = decrypted.sapling_outputs().iter().filter_map(|output| {
        Some(DecryptedOutput {
            pool: "sapling",
            index: output.index(),
            value_zatoshis: in_range(output.note().value().inner())?,
            memo: output.memo().as_slice().to_vec(),
        })
    });
    let orchard = decrypted.orchard_outputs().iter().filter_map(|output| {
        Some(DecryptedOutput {
            pool: "orchard",
            index: output.index(),
            value_zatoshis: in_range(output.note().0.value().inner())?,
            memo: output.memo().as_slice().to_vec(),
        })
    });
    let ironwood = decrypted.ironwood_outputs().iter().filter_map(|output| {
        Some(DecryptedOutput {
            pool: "ironwood",
            index: output.index(),
            value_zatoshis: in_range(output.note().0.value().inner())?,
            memo: output.memo().as_slice().to_vec(),
        })
    });
    sapling.chain(orchard).chain(ironwood).collect()
}

/// The value of a decrypted note, or none when it is above the most a
/// transaction can hold. Decryption does not check the value, and the
/// transaction comes from a server: an output with such a value is in no
/// valid transaction, so it is left out where reading it would panic in
/// `note_value` or give a value the Dart side cannot hold.
fn in_range(value: u64) -> Option<u64> {
    Zatoshis::from_u64(value).ok().map(u64::from)
}

/// ZIP 302's empty memo: `0xF6` followed by zero padding.
fn is_empty_memo(bytes: &[u8]) -> bool {
    match bytes.split_first() {
        Some((0xF6, rest)) => rest.iter().all(|b| *b == 0),
        None => true,
        _ => bytes.iter().all(|b| *b == 0),
    }
}
