use cms::cert::x509::der::asn1::OctetStringRef;
use cms::cert::x509::der::{Decode, Encode};
use cms::content_info::ContentInfo;
use cms::signed_data::SignedData;

/// The content signed by a CMS envelope; the signature is not checked.
pub(crate) fn signed_content(data: &[u8]) -> Result<Vec<u8>, String> {
    let told = |error: cms::cert::x509::der::Error| format!("CMS {error}");
    let envelope = ContentInfo::from_der(data).map_err(told)?;
    let signed: SignedData = envelope.content.decode_as().map_err(told)?;
    let content = signed.encap_content_info.econtent.ok_or("CMS has no content")?;
    let content = content.to_der().map_err(told)?;
    Ok(OctetStringRef::from_der(&content).map_err(told)?.as_bytes().to_vec())
}
