# Local RAG Manager

A local document indexing and search manager for Kali, Debian, or Ubuntu running in Linux or Windows Subsystem for Linux (WSL). It turns a folder of notes and project files into a searchable local index, with an optional browser interface and optional integration with OpenCode.

## Project layout

| File or directory | Purpose |
| --- | --- |
| `local-rag-manager.sh` | **Entry point.** Start the manager with this script. It handles setup, configuration, terminal menus, action routing, and integration between the modules. |
| `lib/rag_pipeline.py` | Scans files, extracts and chunks text, creates embeddings, builds the ChromaDB index, performs hybrid searches, and serves the MCP search tool. |
| `lib/rag_web.py` | Runs the optional HTTP server and contains the browser frontend for setup, ingestion, search, settings, and index maintenance. |
| `README.md` | Project overview, software stack, setup instructions, and maintenance notes. |
| `old/` | Archived earlier script versions. The current entry point does not load files from this directory. |

Keep `lib/` beside `local-rag-manager.sh`. The entry point resolves its supporting modules relative to its own location, so you can launch it from any working directory.

## What it does

- Scans a selected folder and reports which supported files can be indexed.
- Extracts text, divides it into overlapping chunks, and creates embeddings locally with Sentence Transformers.
- Stores vectors in ChromaDB and combines semantic vector retrieval with BM25 keyword search.
- Provides interactive terminal search and an optional browser frontend.
- Optionally registers the current index with OpenCode as an MCP search tool.
- Creates inventory and asset audit reports and supports configurable ingestion, statistics, backups, restore, rebuild, and index deletion.

This project provides document retrieval. It does not host a chat model or generate answers on its own. Search results can be read directly or passed to a chat client such as OpenCode as context.

## Software stack

| Layer | Software | Role |
| --- | --- | --- |
| Operating environment | Kali, Debian, or Ubuntu; native Linux or WSL | Runs the manager and indexing pipeline |
| System prerequisites | Python 3, `python3-venv`, `python3-pip`, compiler/build tools, Git, curl, wget, pciutils | Runtime setup, package installation, and utilities |
| Python environment | Virtual environment with pip, setuptools, and wheel | Isolates RAG dependencies from system Python |
| Embeddings and inference | PyTorch, torchvision, torchaudio, Sentence Transformers | Encodes document chunks and queries |
| Default embedding model | `BAAI/bge-small-en-v1.5` | Converts text into vectors for semantic retrieval |
| Vector storage | ChromaDB | Stores and retrieves embedding vectors |
| Keyword retrieval | `rank-bm25` | Complements semantic results with lexical matches |
| Document parsing | pypdf and Python parsing libraries | Extracts text and metadata from supported files |
| MCP integration | `mcp<2` and OpenCode CLI | Exposes local search to OpenCode |
| Optional web frontend | Python standard-library HTTP server and browser JavaScript | Provides local browser-based management and search |

The manager offers CPU and NVIDIA CUDA PyTorch builds. For NVIDIA GPU use in WSL, the Windows NVIDIA driver must expose the GPU to WSL. Do not install a Linux NVIDIA driver inside WSL for this setup. Docker is not required.

## Supported file types

By default, the indexer includes Markdown, plain text, reStructuredText, logs, PDF, JSON, JSONL, YAML, TOML, CSV, TSV, XML, HTML, shell scripts, PowerShell, and common programming and configuration files. Extensions, exclusions, maximum file size, chunk size, overlap, embedding model, and device can be changed in project ingestion settings.

Common generated folders such as `.git`, `.obsidian`, virtual environments, `node_modules`, build output, and caches are excluded by default. Symbolic links are not followed by default. OCR is disabled by default, so image-only scanned PDFs may not produce searchable text.

## Requirements

- Kali, Debian, or Ubuntu with Bash and `apt-get`.
- Internet access for package installation and for downloading the embedding model on first use.
- `sudo` access or a root shell to install system packages.
- Free disk space for PyTorch, model files, and the index. PyTorch packages can require several gigabytes.
- A source folder accessible from Linux or WSL.
- OpenCode CLI in the same Linux or WSL environment only if you want its integration. Recommended setup installs it if missing.

The manager is intended for Linux and WSL. It does not run directly in PowerShell or Command Prompt.

## Getting started

From the project directory, run:

```bash
chmod +x local-rag-manager.sh
./local-rag-manager.sh
```

Select a source folder, open **Setup**, and run the recommended setup. This installs system prerequisites, creates the Python environment, installs PyTorch and RAG packages, and installs OpenCode if it is not already available. Choose a CPU or CUDA PyTorch build, then use **Ingest & search** to build the index.

The manager accepts Linux paths, home-relative paths such as `~/Documents/notes`, and Windows paths such as `C:\Users\you\Documents\notes`. Windows folders are accessible in WSL through paths such as `/mnt/c/Users/you/Documents/notes`.

### Command-line options

```bash
./local-rag-manager.sh -s /path/to/notes       # Set the source folder
./local-rag-manager.sh -w ~/my-rag-workspace   # Set the workspace root
./local-rag-manager.sh -c                      # Print status and exit
./local-rag-manager.sh --web                   # Start browser frontend on localhost:8765
./local-rag-manager.sh --web --network         # Share frontend on the local network
./local-rag-manager.sh -h                      # Show command-line help
```

## Browser frontend

Run `./local-rag-manager.sh --web` from WSL and open [http://localhost:8765](http://localhost:8765) in a browser on the same computer. Keep the WSL process running while using the page. Press Ctrl+C in its terminal to stop the server.

The frontend provides project status, source selection, setup steps, scanning and preview, ingestion, search, settings, backups, restore, and index maintenance. Its recommended setup includes OpenCode installation, and the OpenCode connection action checks and installs OpenCode when needed.

Network mode is intended for a trusted local network. The manager attempts to configure WSL port forwarding and a Windows firewall rule for the local subnet. Windows administrator approval may be required. To enable frontend password protection, create `password.txt` beside the entry point with the password on its first line, then restart the manager. Do not expose this service to the public internet.

## OpenCode integration

OpenCode integration is optional. Build the index first, then choose **Register / refresh** in the OpenCode section. The manager registers a global MCP server named `localrag` for the selected source. OpenCode must run in the same Linux or WSL environment so it can access the Python environment and project files.

In OpenCode, run `/mcps` to confirm that `localrag` is connected. Choose a provider and model using OpenCode's normal connection and model commands. OpenCode remains the chat client; the MCP tool searches the local index and returns relevant passages.

OpenCode starts the search process on demand after registration. Keep the configured source folder, index, and RAG virtual environment available. If you change the selected source, ingest it and register or refresh the connection again.

## Data locations

Unless changed, the manager uses:

- Configuration: `~/.config/rag-manager/config.json`
- Workspace: `~/rag-workspace`
- Shared Python environment: `~/rag-workspace/venv`
- Generated project data: `~/rag-workspace/projects/<source-name>/`
- Index: `~/rag-workspace/projects/<source-name>/index/`
- Reports and backups: `~/rag-workspace/projects/<source-name>/reports/`
- Ingestion settings: `~/rag-workspace/projects/<source-name>/config/ingestion.json`

Changing the workspace root does not move existing data. The source folder is read during indexing. Generated data is written to the workspace.

## Privacy notes

Indexing and search run locally in Linux. The embedding model may be downloaded from its model host the first time it is used. The browser frontend binds to localhost by default. Network mode makes it reachable to other devices on the local network, so use a password and a trusted network.

The OpenCode MCP registration contains local paths used to start the search process. Keep those paths in place while using the registration.

## Troubleshooting

- **`apt-get` is unavailable:** Run the manager in Kali, Debian, or Ubuntu, including through WSL.
- **System package installation fails:** Check that `sudo` is available and that your Linux user can install packages.
- **CUDA is unavailable in WSL:** Check the Windows NVIDIA driver and WSL GPU support. CPU mode remains available.
- **OpenCode is not found after installation:** Restart the WSL shell so its PATH changes take effect, or ensure `~/.opencode/bin` is on PATH.
- **OpenCode cannot find the search tool:** Confirm the index is built, choose **Register / refresh** again, and check `/mcps` in OpenCode.
- **Scanned PDFs have no searchable text:** OCR is disabled by default. Use text-based PDFs or configure a separate OCR workflow.