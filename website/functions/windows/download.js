// Cloudflare Pages Function: /windows/download, the Windows twin of /download.
// Redirects to the signed Setup of the latest public Windows release. The file
// name is fixed by enviouswispr-windows .github/workflows/release.yml, which adds
// it only to a public release; GitHub's "latest" skips drafts and test versions.
//
// Its event has its own name, so Mac download counts and posts do not see it.
import { doorway } from "../download.js";

export const WINDOWS_SETUP_URL =
  "https://github.com/Envious-Labs-LLC/enviouswispr-windows/releases/latest/download/EnviousWispr-Setup.exe";

export const onRequest = doorway({
  target: WINDOWS_SETUP_URL,
  event: "windows_download_redirect",
  app: "enviouswispr-windows",
});
