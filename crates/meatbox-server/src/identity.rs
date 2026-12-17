use super::*;
use ed25519_dalek::Signer;

#[derive(Deserialize)]
pub(super) struct Challenge {
    challenge: String,
}

pub(super) async fn identity(
    State(db): State<App>,
    parts: Parts,
    Json(Challenge { challenge }): Json<Challenge>,
) -> Result<Response> {
    if B64.decode(&challenge).map_err(|_| INVALID)?.len() != 32 {
        return Err(INVALID);
    }
    let origin = endpoint::Origin::of(&parts);
    db.transaction(Access::Read, move |conn, account| {
        let message = format!(
            "meatbox-identity-v1\n{}\n{}\n{}\n{challenge}",
            account.account_id, account.public_key_ed25519, account.public_url
        );
        let mut data = json!(account);
        data["signature"] = json!(B64.encode(account.key.sign(message.as_bytes()).to_bytes()));
        data["challenge"] = json!(challenge);
        let mut response = Json(data).into_response();
        account.add_move(conn, &origin, &mut response)?;
        Ok((response, false))
    })
    .await
}
