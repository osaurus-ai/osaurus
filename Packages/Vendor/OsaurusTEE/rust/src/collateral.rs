//! DCAP collateral fetch for quotes that embed their PCK chain (certification data type 5),
//! following `dcap_qvl::collateral::CollateralClient::fetch` against Intel's PCS.

use std::collections::BTreeMap;

use anyhow::{anyhow, bail, ensure, Context, Result};
use dcap_qvl::intel;
use dcap_qvl::quote::Quote;
use dcap_qvl::QuoteCollateralV3;

const PCK_ID_PCK_CERT_CHAIN: u16 = 5;

/// CRL distribution point of Intel's SGX root CA, the trust anchor `QuoteVerifier::new_prod`
/// compiles in.
const INTEL_ROOT_CA_CRL_URL: &str = "https://certificates.trustedservices.intel.com/IntelSGXRootCA.der";

pub struct Response {
    pub status: u16,
    pub headers: BTreeMap<String, String>,
    pub body: Vec<u8>,
}

impl Response {
    fn header(&self, name: &str) -> Option<String> {
        let (_, value) = self.headers.iter().find(|(k, _)| k.eq_ignore_ascii_case(name))?;
        Some(urlencoding::decode(value).ok()?.into_owned())
    }
}

pub trait Get {
    fn get(&self, url: &str) -> Result<Response>;
}

fn checked_get(http: &impl Get, url: &str) -> Result<Response> {
    let response = http.get(url)?;
    ensure!((200..300).contains(&response.status), "GET {url}: HTTP {}", response.status);
    Ok(response)
}

fn signed_json(body: Vec<u8>, field: &str) -> Result<(String, Vec<u8>)> {
    let value: serde_json::Value = serde_json::from_slice(&body).with_context(|| format!("{field} JSON"))?;
    let inner = value.get(field).ok_or_else(|| anyhow!("missing {field}"))?;
    let signature = value
        .get("signature")
        .and_then(|s| s.as_str())
        .and_then(|s| hex::decode(s).ok())
        .ok_or_else(|| anyhow!("{field} signature must be hex"))?;
    Ok((inner.to_string(), signature))
}

pub fn fetch(http: &impl Get, pcs_url: &str, raw_quote: &[u8]) -> Result<QuoteCollateralV3> {
    let quote = Quote::parse(raw_quote).context("parse quote")?;
    if quote.inner_cert_type() != PCK_ID_PCK_CERT_CHAIN {
        bail!("unsupported certification data type {}", quote.inner_cert_type());
    }
    let pck_chain = String::from_utf8_lossy(quote.inner_cert_data()).into_owned();
    let fmspc = hex::encode_upper(intel::quote_fmspc(&quote)?);
    let ca = intel::quote_ca(&quote)?.as_id_str();
    let tee = if quote.header.is_sgx() { "sgx" } else { "tdx" };
    let base = pcs_url.trim_end_matches('/');

    let crl = checked_get(http, &format!("{base}/sgx/certification/v4/pckcrl?ca={ca}&encoding=der"))?;
    let pck_crl_issuer_chain =
        crl.header("SGX-PCK-CRL-Issuer-Chain").ok_or_else(|| anyhow!("missing SGX-PCK-CRL-Issuer-Chain"))?;

    let tcb = checked_get(http, &format!("{base}/{tee}/certification/v4/tcb?fmspc={fmspc}&update=standard"))?;
    let tcb_info_issuer_chain = tcb
        .header("SGX-TCB-Info-Issuer-Chain")
        .or_else(|| tcb.header("TCB-Info-Issuer-Chain"))
        .ok_or_else(|| anyhow!("missing TCB-Info-Issuer-Chain"))?;
    let (tcb_info, tcb_info_signature) = signed_json(tcb.body, "tcbInfo")?;

    let qe = checked_get(http, &format!("{base}/{tee}/certification/v4/qe/identity?update=standard"))?;
    let qe_identity_issuer_chain = qe
        .header("SGX-Enclave-Identity-Issuer-Chain")
        .ok_or_else(|| anyhow!("missing SGX-Enclave-Identity-Issuer-Chain"))?;
    let (qe_identity, qe_identity_signature) = signed_json(qe.body, "enclaveIdentity")?;

    let root_ca_crl = checked_get(http, INTEL_ROOT_CA_CRL_URL)?.body;

    Ok(QuoteCollateralV3 {
        pck_crl_issuer_chain,
        root_ca_crl,
        pck_crl: crl.body,
        tcb_info_issuer_chain,
        tcb_info,
        tcb_info_signature,
        qe_identity_issuer_chain,
        qe_identity,
        qe_identity_signature,
        pck_certificate_chain: Some(pck_chain),
    })
}
