# hf-model-archive

Scripts for downloading Hugging Face model files to a local folder and checking
that the copies match what the Hugging Face API reports.

They were written for an offline model archive on an external SSD. The usual
job is a few large GGUF files, sometimes split across parts, pulled over a
phone hotspot or another flaky link. Mid-transfer drops were common, and IPv6
connection resets were enough of a problem that the downloader forces IPv4.

## What is in the repo

- `Download-HfModel.ps1` and `download-hf-model.sh` download a list of files
  from one repo with `curl -4 -L -C - --retry 5`. Partial files are resumed.
  Each file's start and end are written to a log (default: `dl.log` in the
  output folder).
- `Verify-HfModel.ps1` and `verify-hf-model.sh` compare local file sizes, byte
  for byte, with `/api/models/<repo>/paths-info/<revision>` (and
  `/api/models/<repo>/tree/<revision>` if that call fails). When the API
  includes an LFS oid, the scripts also check SHA-256. If every file passes,
  they write `DONE.txt` in the output folder.

The PowerShell scripts target Windows PowerShell 5.1 and use `curl.exe`, not
the `curl` alias. The shell scripts need bash and curl. The verifier also
needs python3 to read the API (`hf_meta.py`).

## Usage

Download the two-part Unsloth Qwen 4 35B-A3B Q4_K_XL GGUF plus the mmproj file,
flattening the names into one folder:

```powershell
.\Download-HfModel.ps1 `
  -Repo "unsloth/Qwen4-35B-A3B-GGUF" `
  -OutDir "X:\ModelArchive\Qwen4-35B-A3B" `
  -Files @(
    "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf",
    "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf",
    "mmproj-BF16.gguf"
  )

.\Verify-HfModel.ps1 `
  -Repo "unsloth/Qwen4-35B-A3B-GGUF" `
  -OutDir "X:\ModelArchive\Qwen4-35B-A3B" `
  -Files @(
    "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf",
    "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf",
    "mmproj-BF16.gguf"
  )
```

The same job in bash:

```bash
./download-hf-model.sh \
  --repo unsloth/Qwen4-35B-A3B-GGUF \
  --out-dir ./models/Qwen4-35B-A3B \
  --file UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf \
  --file UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf \
  --file mmproj-BF16.gguf

./verify-hf-model.sh \
  --repo unsloth/Qwen4-35B-A3B-GGUF \
  --out-dir ./models/Qwen4-35B-A3B \
  --file UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf \
  --file UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf \
  --file mmproj-BF16.gguf
```

By default, files are stored under the output folder using only the leaf name,
so a split GGUF like `UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf`
lands next to `mmproj-BF16.gguf`. Pass `-PreservePath` or `--preserve-path` if
you want the repo subfolders kept. If two files would share the same leaf name,
the download script stops unless you preserve paths.

If a download is interrupted, run the same command again. `curl -C -` continues
from the existing partial file. After a successful verify, `DONE.txt` lists the
files, sizes, and hashes that matched. A failed verify removes a leftover
`DONE.txt`.

## Gated models

These scripts never accept gated-model terms, never log in, and do not take an
access token. If Hugging Face returns 401 or 403, the script stops. If you want
that repo, open it in a browser and decide about the terms yourself.

## License

MIT. See [LICENSE](LICENSE).
