# DeveIscsiBootLink 1.0.1.0, Microsoft-signed

- **Submission:** `DeveIscsiBootLink-1.0.1.0-x64-attestation-unsigned.cab` from release 1.0.1-beta (commit `ba30a5f`),
  SHA-256 `39E32CB001248CB4CC4DF6DFB2FDA3A6ADF05D081FC728DE415C0E5BB120DC70`. Partner Center submission 1152921505702803875.
- **Returned:** 2026-12-22, `Signed_1152921505702803875.zip`, SHA-256
  `582CE4AEED701AE040C1577FB26AB75A6C50D38977247DC1FE7CCD81481C43DE`.
- **Signed for:** Windows 10 and 11 x64, up to Windows 11 26H1 (attestation signing).
- **Signed driver:** `DeveIscsiBootLink.sys`, SHA-256 `14D8A81156000EC75AE96AA9B4D4525D5EC1F03064DDABED9703B10D832FFA4F`,
  Authenticode image digest `30310CDB69028F5E946D5EBA34A01A64FAAE6668C48AF8BA68C3FF2E71A1E1EC`. The unsigned submission
  and the lab-signed 1.0.1-beta driver have the same image digest, and the INF is unchanged.
- **Hardware test:** the lab-signed 1.0.1-beta driver passed a full shutdown on a laptop that boots over iSCSI through a
  USB network card (2026-12-19): both power relations present, the final cache flush succeeded and the iSCSI logout was
  acknowledged. The Microsoft-signed file itself, with Secure Boot on, still has to be tested on hardware.
