use super::*;
use ed25519_dalek::Signer;

#[derive(Deserialize)]
pub(super) struct Challenge {
    challenge: String,
}

pub(super) async fn identity(
    State(db): State<App>,
    Json(Challenge { challenge }): Json<Challenge>,
) -> Result<Json<Value>> {
    if B64.decode(&challenge).map_err(|_| INVALID)?.len() != 32 {
        return Err(INVALID);
    }
    let account = &db.account;
    let message = format!(
        "meatbox-identity-v1\n{}\n{}\n{}\n{challenge}",
        account.account_id, account.public_key_ed25519, account.public_url
    );
    let mut data = json!(account);
    data["signature"] = json!(B64.encode(account.key.sign(message.as_bytes()).to_bytes()));
    data["challenge"] = json!(challenge);
    Ok(Json(data))
}
