use anyhow::Result;
use ratatui::{
    backend::CrosstermBackend,
    crossterm::{
        event::{self, DisableMouseCapture, EnableMouseCapture, Event, KeyCode, KeyModifiers},
        execute,
        terminal::{disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen},
    },
    Terminal,
};
use std::{collections::HashMap, io, sync::Arc};
use tokio::sync::{mpsc, Mutex};
use tracing_subscriber::{fmt, prelude::*, EnvFilter};

mod app;
mod browser;
mod extension_downloader;
mod kitty;
mod listener_labels;
mod tabs;
mod theme;
mod types;
mod websocket;

use app::App;
use browser::{create_shared_browser_manager, run_browser_manager, BrowserCommand};
use extension_downloader::{ChunkedDownload, ExtensionDownloader};
use types::AppEvent;

fn print_version() {
    println!(
        "ext_analyzer {} ({}-{})",
        env!("CARGO_PKG_VERSION"),
        std::env::consts::OS,
        std::env::consts::ARCH
    );
}

fn print_help() {
    println!(
        "ExtPorter analyzer client {}\n\n\
         Usage: ext_analyzer [OPTIONS]\n\n\
         Options:\n  \
           --version, -V   Print version and exit\n  \
           --help, -h      Print this help and exit\n  \
           --reset-reports Delete all server testing reports (requires confirmation phrase)\n\n\
         Environment:\n  \
           WS_URL             WebSocket server URL (default: ws://localhost:8080)\n  \
           CHROME_OLD         Path to an executable or Chrome version directory for MV2\n  \
           CHROME_LATESTS     Path to an executable or Chrome version directory for MV3\n  \
           EXT_ANALYZER_LOG   Path to the log file (default: <temp-dir>/ext_analyzer.log)",
        env!("CARGO_PKG_VERSION")
    );
}

fn is_reset_confirmation(line: &str) -> bool {
    line.trim_end_matches(['\r', '\n']) == "Yes do as I say"
}

async fn reset_reports_cli() -> Result<()> {
    use futures_util::{SinkExt, StreamExt};
    use std::io::Write;
    use tokio_tungstenite::{connect_async, tungstenite::Message};

    let ws_url = websocket::get_ws_url();
    println!(
        "WARNING: This will permanently delete ALL reports from the ExtPorter server at {}.",
        ws_url
    );
    println!("Type exactly 'Yes do as I say' to continue.");
    print!("> ");
    std::io::stdout().flush()?;

    let mut input = String::new();
    std::io::stdin().read_line(&mut input)?;
    if !is_reset_confirmation(&input) {
        println!("Aborted: confirmation did not match.");
        std::process::exit(1);
    }

    let (stream, _) = connect_async(&ws_url).await.map_err(|e| {
        anyhow::anyhow!(
            "Failed to connect to ExtPorter server at {}: {}. Is the SSH tunnel running?",
            ws_url,
            e
        )
    })?;
    let (mut write, mut read) = stream.split();

    let request = serde_json::json!({
        "type": "db_query",
        "id": "reset_reports",
        "method": "resetReports",
        "params": { "confirmation": "Yes do as I say" }
    });
    write
        .send(Message::Text(request.to_string().into()))
        .await
        .map_err(|e| anyhow::anyhow!("Failed to send reset request: {}", e))?;

    let deadline = tokio::time::Instant::now() + tokio::time::Duration::from_secs(15);
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            anyhow::bail!("Timed out waiting for server response");
        }
        match tokio::time::timeout(remaining, read.next()).await {
            Err(_) => anyhow::bail!("Timed out waiting for server response"),
            Ok(None) => anyhow::bail!("Server closed connection before responding"),
            Ok(Some(Err(e))) => return Err(e.into()),
            Ok(Some(Ok(Message::Text(text)))) => {
                if let Ok(value) = serde_json::from_str::<serde_json::Value>(&text) {
                    if value.get("type").and_then(|v| v.as_str()) == Some("db_response")
                        && value.get("id").and_then(|v| v.as_str()) == Some("reset_reports")
                    {
                        if let Some(error) = value.get("error").and_then(|v| v.as_str()) {
                            anyhow::bail!("Server error: {}", error);
                        }
                        let deleted = value
                            .get("result")
                            .and_then(|r| r.get("deletedCount"))
                            .and_then(|v| v.as_u64())
                            .unwrap_or(0);
                        println!(
                            "✓ Reset reports: deleted {} report document(s) from the server.",
                            deleted
                        );
                        return Ok(());
                    }
                }
            }
            Ok(Some(Ok(Message::Close(_)))) => {
                anyhow::bail!("Server closed connection before responding")
            }
            Ok(Some(Ok(_))) => {}
        }
    }
}

fn resolve_log_path(value: Option<std::ffi::OsString>) -> std::path::PathBuf {
    match value {
        Some(path) if !path.is_empty() => std::path::PathBuf::from(path),
        _ => std::env::temp_dir().join("ext_analyzer.log"),
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    // Handle CLI flags before initializing the terminal/async services.
    for arg in &args {
        match arg.as_str() {
            "--version" | "-V" => {
                print_version();
                return Ok(());
            }
            "--help" | "-h" => {
                print_help();
                return Ok(());
            }
            _ => {}
        }
    }

    // Load environment variables (`.env` for server/dev; `.env.client` for bundled clients)
    dotenv::dotenv().ok();
    dotenv::from_filename(".env.client").ok();

    if args.iter().any(|arg| arg == "--reset-reports") {
        return reset_reports_cli().await;
    }

    // Setup tracing with file output (since terminal is used for UI)
    let log_path = resolve_log_path(std::env::var_os("EXT_ANALYZER_LOG"));
    if let Some(parent) = log_path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let log_file = std::fs::File::create(&log_path).ok();
    if let Some(file) = log_file {
        let file_layer = fmt::layer()
            .with_writer(file)
            .with_ansi(false);
        
        tracing_subscriber::registry()
            .with(EnvFilter::from_default_env().add_directive("ext_analyzer=debug".parse().unwrap()))
            .with(file_layer)
            .init();
    }

    // Setup terminal - fall back to headless mode if terminal is not available
    let terminal_available = match enable_raw_mode() {
        Ok(_) => true,
        Err(e) => {
            eprintln!("TUI not available, running in headless mode: {}", e);
            false
        }
    };

    if terminal_available {
        let mut stdout = io::stdout();
        execute!(stdout, EnterAlternateScreen, EnableMouseCapture)?;
        let backend = CrosstermBackend::new(stdout);
        let mut terminal = Terminal::new(backend)?;

        // Create application
        let (tx, rx) = mpsc::unbounded_channel();
        let ws_sender: websocket::WebSocketSender = Arc::new(Mutex::new(None));
        let mut app = App::new(tx.clone(), ws_sender.clone());

        // Create extension downloader
        let extension_downloader = Arc::new(Mutex::new(
            ExtensionDownloader::new().expect("Failed to create extension downloader"),
        ));

        // Create chunked downloads state (for large extensions)
        let chunked_downloads: Arc<Mutex<HashMap<String, ChunkedDownload>>> =
            Arc::new(Mutex::new(HashMap::new()));

        // Create browser manager
        let browser_manager = create_shared_browser_manager();
        let (browser_cmd_tx, browser_cmd_rx) = mpsc::unbounded_channel::<BrowserCommand>();

        // Spawn browser manager task
        let browser_event_tx = tx.clone();
        let browser_manager_clone = browser_manager.clone();
        tokio::spawn(async move {
            if let Err(e) = run_browser_manager(browser_event_tx, browser_cmd_rx, browser_manager_clone).await {
                tracing::error!("Browser manager error: {}", e);
            }
        });

        // Spawn WebSocket task
        let event_tx = tx.clone();
        let ws_sender_clone = ws_sender.clone();
        tokio::spawn(async move {
            if let Err(e) = websocket::run_websocket_client(event_tx, ws_sender_clone).await {
                eprintln!("WebSocket error: {}", e);
            }
        });

        // Spawn input handler
        let input_tx = tx;
        tokio::spawn(async move {
            loop {
                if event::poll(std::time::Duration::from_millis(100)).unwrap() {
                    if let Event::Key(key) = event::read().unwrap() {
                        if input_tx.send(AppEvent::Input(key)).is_err() {
                            break;
                        }
                    }
                }
            }
        });

        // Run app
        let result = run_app(
            &mut terminal,
            &mut app,
            rx,
            ws_sender.clone(),
            extension_downloader,
            chunked_downloads,
            browser_cmd_tx,
        )
        .await;

        // Cleanup: close browsers before exiting
        {
            let mut manager = browser_manager.lock().await;
            manager.close_all().await;
        }

        // Restore terminal
        disable_raw_mode()?;
        execute!(
            terminal.backend_mut(),
            LeaveAlternateScreen,
            DisableMouseCapture
        )?;
        terminal.show_cursor()?;

        result
    } else {
        // Headless mode: run only websocket client and print events to stdout
        let (tx, mut rx) = mpsc::unbounded_channel();
        let ws_sender: websocket::WebSocketSender = Arc::new(Mutex::new(None));

        // Spawn WebSocket task
        let event_tx = tx.clone();
        let ws_sender_clone = ws_sender.clone();
        tokio::spawn(async move {
            if let Err(e) = websocket::run_websocket_client(event_tx, ws_sender_clone).await {
                eprintln!("WebSocket error: {}", e);
            }
        });

        // Print events until Ctrl+C
        loop {
            tokio::select! {
                Some(event) = rx.recv() => {
                    println!("EVENT: {:?}", event);
                }
                _ = tokio::signal::ctrl_c() => {
                    println!("Received Ctrl+C, shutting down");
                    break;
                }
            }
        }

        Ok(())
    }
}

async fn run_app(
    terminal: &mut Terminal<CrosstermBackend<io::Stdout>>,
    app: &mut App,
    mut rx: mpsc::UnboundedReceiver<AppEvent>,
    ws_sender: websocket::WebSocketSender,
    extension_downloader: Arc<Mutex<ExtensionDownloader>>,
    chunked_downloads: Arc<Mutex<HashMap<String, ChunkedDownload>>>,
    browser_cmd_tx: mpsc::UnboundedSender<BrowserCommand>,
) -> Result<()> {
    // Create a ticker for regular redraws (60 FPS for smooth animations)
    let mut redraw_interval = tokio::time::interval(std::time::Duration::from_millis(16));
    
    loop {
        tokio::select! {
            // Redraw on a timer (~60 FPS for smooth animations)
            _ = redraw_interval.tick() => {
                terminal.draw(|f| {
                    app.draw(f);
                })?;
            }
            
            // Handle events as they come in
            Some(event) = rx.recv() => {
                match event {
                    AppEvent::Input(key) => {
                        // Global quit handlers - Ctrl+C or Ctrl+Q only
                        if (key.code == KeyCode::Char('c')
                            && key.modifiers.contains(KeyModifiers::CONTROL))
                            || (key.code == KeyCode::Char('q')
                                && key.modifiers.contains(KeyModifiers::CONTROL))
                        {
                            return Ok(());
                        }

                        // Handle input (Esc is never used to quit)
                        app.handle_input(key)?;
                    }
                    AppEvent::WebSocketConnecting => {
                        app.handle_websocket_connecting();
                    }
                    AppEvent::WebSocketConnected => {
                        app.handle_websocket_connected();
                    }
                    AppEvent::WebSocketDisconnected => {
                        app.handle_websocket_disconnected();
                        // Clear loading flag on disconnect to avoid spinner stuck on
                        app.set_loading_extensions(false);
                    }
                    AppEvent::WebSocketMessage(msg) => {
                        app.handle_websocket_message(msg);
                    }
                    AppEvent::WebSocketBinaryMessage(data) => {
                        // Handle binary extension download data
                        handle_binary_extension_data(app, &extension_downloader, &chunked_downloads, data).await;
                    }
                    AppEvent::WebSocketError(err) => {
                        app.handle_websocket_error(err);
                        // Clear loading flag on websocket error
                        app.set_loading_extensions(false);
                    }
                    AppEvent::SendWebSocketMessage(msg) => {
                        // If this is a getExtensions request, show loading indicator and start timeout
                        if msg.contains("getExtensionsWithStats") || msg.contains("\"id\":\"get_extensions\"") {
                            app.set_loading_extensions(true);
                            // Spawn a timeout to clear loading flag after 10s as a fallback
                            let tx_clone = app.tx.clone();
                            tokio::spawn(async move {
                                tokio::time::sleep(std::time::Duration::from_secs(10)).await;
                                let _ = tx_clone.send(AppEvent::ClearExtensionsLoading);
                            });
                        }
                        // Send message through WebSocket
                        if let Some(sender) = ws_sender.lock().await.as_ref() {
                            let _ = sender.send(msg);
                        }
                    }
                    AppEvent::ClearExtensionsLoading => {
                        app.set_loading_extensions(false);
                    }
                    AppEvent::ExtensionsLoaded(_) => {
                        // This is handled in handle_websocket_message, no action needed here
                    }
                    AppEvent::SwitchToTab(tab_index) => {
                        app.switch_to_tab(tab_index);
                    }
                    AppEvent::Quit => {
                        return Ok(());
                    }
                    AppEvent::LoadNextUntestedExtension => {
                        app.handle_load_next_untested_extension();
                    }
                    AppEvent::LoadPreviousUntestedExtension => {
                        app.handle_load_previous_untested_extension();
                    }
                    AppEvent::LoadFirstUntestedExtension => {
                        app.handle_load_first_untested_extension();
                    }
                    AppEvent::LLMDescriptionReceived(ext_id, description) => {
                        app.handle_llm_description_received(ext_id, description);
                    }
                    AppEvent::LLMDescriptionError(ext_id, error) => {
                        app.handle_llm_description_error(ext_id, error);
                    }
                    AppEvent::LLMFixStarted(ext_id) => {
                        app.handle_llm_fix_started(ext_id);
                    }
                    AppEvent::LLMFixSuccess(ext_id, modified_files) => {
                        app.handle_llm_fix_success(ext_id.clone(), modified_files);
                        // Invalidate cache and trigger re-download so the fixed extension is used
                        let _ = app.tx.send(AppEvent::InvalidateExtensionCache(ext_id));
                    }
                    AppEvent::LLMFixError(ext_id, error) => {
                        app.handle_llm_fix_error(ext_id, error);
                    }
                    AppEvent::InvalidateExtensionCache(ext_id) => {
                        // Invalidate the cached extension so it gets re-downloaded with the fixes
                        let mut downloader = extension_downloader.lock().await;
                        downloader.invalidate_cache(&ext_id);
                        drop(downloader);
                        
                        // Trigger a fresh download if this is the currently selected extension
                        if app.get_selected_extension_id() == Some(&ext_id) {
                            let _ = app.tx.send(AppEvent::DownloadExtension(ext_id));
                        }
                    }

                    // Extension download events
                    AppEvent::DownloadExtension(ext_id) => {
                        // Request extension download from server
                        app.handle_extension_download_started(ext_id.clone());
                        
                        // Check if we have it cached with same hash
                        let downloader = extension_downloader.lock().await;
                        let cached_hash = downloader.get_cached_hash(&ext_id);
                        drop(downloader);
                        
                        let msg = if let Some(hash) = cached_hash {
                            format!("DOWNLOAD_EXTENSION:{}:{}", ext_id, hash)
                        } else {
                            format!("DOWNLOAD_EXTENSION:{}", ext_id)
                        };
                        
                        if let Some(sender) = ws_sender.lock().await.as_ref() {
                            let _ = sender.send(msg);
                        }
                    }
                    AppEvent::ExtensionDownloadStarted(ext_id) => {
                        app.handle_extension_download_started(ext_id);
                    }
                    AppEvent::ExtensionDownloaded(ext_id, mv2_path, mv3_path) => {
                        app.handle_extension_downloaded(ext_id, mv2_path, mv3_path);
                    }
                    AppEvent::ExtensionDownloadCached(ext_id, mv2_path, mv3_path) => {
                        app.handle_extension_download_cached(ext_id, mv2_path, mv3_path);
                    }
                    AppEvent::ExtensionDownloadCacheHit(ext_id) => {
                        // Server confirmed our cached version is valid - get paths from downloader
                        let mut downloader = extension_downloader.lock().await;
                        downloader.touch_cached(&ext_id);
                        if let Some((mv2_path, mv3_path)) = downloader.get_cached(&ext_id) {
                            app.handle_extension_download_cached(ext_id, mv2_path, mv3_path);
                        } else {
                            app.handle_extension_download_error(
                                ext_id,
                                "Cache inconsistency: server confirmed cache but local cache missing".to_string(),
                            );
                        }
                    }
                    AppEvent::ExtensionDownloadError(ext_id, error) => {
                        app.handle_extension_download_error(ext_id, error);
                    }
                    AppEvent::ExtensionDownloadProgress {
                        ext_id,
                        chunks_received,
                        total_chunks,
                        bytes_received,
                        total_bytes,
                    } => {
                        app.handle_extension_download_progress(
                            ext_id,
                            chunks_received,
                            total_chunks,
                            bytes_received,
                            total_bytes,
                        );
                    }

                    // Browser events
                    AppEvent::LaunchBrowsers(mv2_path, mv3_path) => {
                        let _ = browser_cmd_tx.send(BrowserCommand::LaunchDual {
                            mv2_path,
                            mv3_path,
                        });
                    }
                    AppEvent::BrowserLaunched => {
                        app.handle_browser_launched();
                    }
                    AppEvent::BrowserLaunchError(error) => {
                        app.handle_browser_launch_error(error);
                    }
                    AppEvent::BrowserClosed => {
                        app.handle_browser_closed();
                    }
                    AppEvent::CloseBrowsersCmd => {
                        let _ = browser_cmd_tx.send(BrowserCommand::CloseBrowsers);
                    }
                    AppEvent::ExtensionLoadStatus {
                        browser_type,
                        loaded,
                        id,
                        name,
                        error_message,
                    } => {
                        app.handle_extension_load_status(
                            browser_type,
                            loaded,
                            id,
                            name,
                            error_message,
                        );
                    }

                    // Kitty events
                    AppEvent::OpenKittyTab(mv2_path, mv3_path) => {
                        // Spawn on blocking thread to avoid blocking the async runtime
                        let tx_clone = app.tx.clone();
                        tracing::info!("Opening folders for {:?} and {:?}", mv2_path, mv3_path);
                        tokio::task::spawn_blocking(move || {
                            let kitty_result = match kitty::check_kitty_availability() {
                                Ok(kitty_remote) => {
                                    tracing::info!("Kitty remote available, opening folders");
                                    kitty_remote
                                        .open_extension_folders(&mv2_path, &mv3_path)
                                        .map(|()| "kitty".to_string())
                                }
                                Err(e) => Err(kitty::KittyError::CommandFailed(e)),
                            };

                            match kitty_result {
                                Ok(_) => {
                                    tracing::info!("Opened extension folders in kitty");
                                    let _ = tx_clone.send(AppEvent::KittyTabOpened);
                                }
                                Err(kitty_err) => {
                                    tracing::warn!(
                                        "Kitty opening unavailable/failed ({}), trying fallback",
                                        kitty_err
                                    );
                                    match kitty::open_extension_folders_fallback(
                                        &mv2_path, &mv3_path,
                                    ) {
                                        Ok(method) => {
                                            tracing::info!(
                                                "Opened extension folders with fallback: {}",
                                                method
                                            );
                                            let _ = tx_clone.send(AppEvent::KittyTabOpened);
                                        }
                                        Err(fallback_err) => {
                                            tracing::error!(
                                                "Failed to open extension folders: kitty={}, fallback={}",
                                                kitty_err,
                                                fallback_err
                                            );
                                            let _ = tx_clone.send(AppEvent::KittyTabError(
                                                format!(
                                                    "{} (fallback also failed: {})",
                                                    kitty_err, fallback_err
                                                ),
                                            ));
                                        }
                                    }
                                }
                            }
                        });
                    }
                    AppEvent::KittyTabOpened => {
                        app.handle_kitty_tab_opened();
                    }
                    AppEvent::KittyTabError(error) => {
                        app.handle_kitty_tab_error(error);
                    }
                }
            }
            
            else => break,
        }
    }
    
    Ok(())
}

/// Handle binary extension data from WebSocket
async fn handle_binary_extension_data(
    app: &mut App,
    extension_downloader: &Arc<Mutex<ExtensionDownloader>>,
    chunked_downloads: &Arc<Mutex<HashMap<String, ChunkedDownload>>>,
    data: Vec<u8>,
) {
    // Binary formats from server:
    //
    // Small extensions (single message):
    //   "DOWNLOAD_EXTENSION_START:{ext_id}:{size}:{hash}\n" + binary payload
    //
    // Cached:
    //   "DOWNLOAD_EXTENSION_CACHED:{ext_id}\n"
    //
    // Chunked (large extensions):
    //   "DOWNLOAD_EXTENSION_CHUNK_START:{ext_id}:{total_size}:{total_chunks}:{payload_hash}:{dir_hash}"
    //   "DOWNLOAD_EXTENSION_CHUNK:{ext_id}:{chunk_index}:{chunk_size}\n" + binary chunk
    //   "DOWNLOAD_EXTENSION_CHUNK_END:{ext_id}"
    //
    // Error:
    //   "DOWNLOAD_EXTENSION_ERROR:{ext_id}:{error}"

    // Try to find newline separator for header
    let newline_pos = data.iter().position(|&b| b == b'\n');
    let header = if let Some(pos) = newline_pos {
        String::from_utf8_lossy(&data[..pos]).to_string()
    } else {
        // No newline - must be a text-only message
        String::from_utf8_lossy(&data).to_string()
    };

    if header.starts_with("DOWNLOAD_EXTENSION_CACHED:") {
        // Hash matched, use cached version
        if let Some(ext_id) = header.strip_prefix("DOWNLOAD_EXTENSION_CACHED:") {
            let mut downloader = extension_downloader.lock().await;
            downloader.touch_cached(ext_id);
            if let Some((mv2_path, mv3_path)) = downloader.get_cached(ext_id) {
                app.handle_extension_download_cached(ext_id.to_string(), mv2_path, mv3_path);
            } else {
                app.handle_extension_download_error(
                    ext_id.to_string(),
                    "Cache inconsistency".to_string(),
                );
            }
        }
    } else if header.starts_with("DOWNLOAD_EXTENSION_CHUNK_START:") {
        // Start of chunked download: DOWNLOAD_EXTENSION_CHUNK_START:{ext_id}:{total_size}:{total_chunks}:{payload_hash}:{dir_hash}
        let parts: Vec<&str> = header
            .strip_prefix("DOWNLOAD_EXTENSION_CHUNK_START:")
            .unwrap_or("")
            .split(':')
            .collect();

        if parts.len() >= 5 {
            let ext_id = parts[0].to_string();
            let total_size: usize = parts[1].parse().unwrap_or(0);
            let total_chunks: usize = parts[2].parse().unwrap_or(0);
            let payload_hash = parts[3].to_string();
            let dir_hash = parts[4].to_string();

            tracing::info!(
                "Starting chunked download for {}: {} bytes, {} chunks",
                ext_id,
                total_size,
                total_chunks
            );

            // Create new chunked download
            let download = ChunkedDownload::new(
                ext_id.clone(),
                total_size,
                total_chunks,
                payload_hash,
                dir_hash,
            );

            // Store in map
            let mut downloads = chunked_downloads.lock().await;
            downloads.insert(ext_id.clone(), download);

            // Send initial progress
            app.handle_extension_download_progress(ext_id, 0, total_chunks, 0, total_size);
        } else {
            tracing::error!("Invalid DOWNLOAD_EXTENSION_CHUNK_START header: {}", header);
        }
    } else if header.starts_with("DOWNLOAD_EXTENSION_CHUNK:") {
        // Chunk data: DOWNLOAD_EXTENSION_CHUNK:{ext_id}:{chunk_index}:{chunk_size}\n + binary
        let parts: Vec<&str> = header
            .strip_prefix("DOWNLOAD_EXTENSION_CHUNK:")
            .unwrap_or("")
            .split(':')
            .collect();

        if parts.len() >= 3 {
            let ext_id = parts[0];
            let chunk_index: usize = parts[1].parse().unwrap_or(0);
            // parts[2] is chunk_size (for validation, not strictly needed)

            if let Some(newline_pos) = newline_pos {
                let chunk_data = data[newline_pos + 1..].to_vec();

                let mut downloads = chunked_downloads.lock().await;
                if let Some(download) = downloads.get_mut(ext_id) {
                    download.add_chunk(chunk_index, chunk_data);

                    let (chunks_received, total_chunks, bytes_received, total_bytes) =
                        download.progress();

                    // Emit progress event
                    app.handle_extension_download_progress(
                        ext_id.to_string(),
                        chunks_received,
                        total_chunks,
                        bytes_received,
                        total_bytes,
                    );

                    tracing::debug!(
                        "Received chunk {}/{} for {} ({} bytes)",
                        chunks_received,
                        total_chunks,
                        ext_id,
                        bytes_received
                    );
                } else {
                    tracing::warn!(
                        "Received chunk for unknown download: {} (chunk {})",
                        ext_id,
                        chunk_index
                    );
                }
            }
        }
    } else if header.starts_with("DOWNLOAD_EXTENSION_CHUNK_END:") {
        // End of chunked download: DOWNLOAD_EXTENSION_CHUNK_END:{ext_id}
        if let Some(ext_id) = header.strip_prefix("DOWNLOAD_EXTENSION_CHUNK_END:") {
            tracing::info!("Chunked download complete for {}, finalizing...", ext_id);

            // Remove from active downloads and finalize
            let download = {
                let mut downloads = chunked_downloads.lock().await;
                downloads.remove(ext_id)
            };

            if let Some(download) = download {
                match download.finalize() {
                    Ok((payload, dir_hash)) => {
                        // Extract the extension
                        let mut downloader = extension_downloader.lock().await;
                        match downloader.extract_extension(ext_id, &payload, &dir_hash) {
                            Ok((mv2_path, mv3_path)) => {
                                app.handle_extension_downloaded(
                                    ext_id.to_string(),
                                    mv2_path,
                                    mv3_path,
                                );
                            }
                            Err(e) => {
                                app.handle_extension_download_error(ext_id.to_string(), e.to_string());
                            }
                        }
                    }
                    Err(e) => {
                        app.handle_extension_download_error(ext_id.to_string(), e.to_string());
                    }
                }
            } else {
                app.handle_extension_download_error(
                    ext_id.to_string(),
                    "Download state not found".to_string(),
                );
            }
        }
    } else if header.starts_with("DOWNLOAD_EXTENSION_START:") {
        // Small extension (single message): DOWNLOAD_EXTENSION_START:{ext_id}:{size}:{hash}
        let parts: Vec<&str> = header
            .strip_prefix("DOWNLOAD_EXTENSION_START:")
            .unwrap_or("")
            .split(':')
            .collect();

        if parts.len() >= 3 {
            let ext_id = parts[0];
            // parts[1] is size (not needed, we have the data)
            let hash = parts[2];

            if let Some(newline_pos) = newline_pos {
                let binary_data = &data[newline_pos + 1..];

                let mut downloader = extension_downloader.lock().await;
                match downloader.extract_extension(ext_id, binary_data, hash) {
                    Ok((mv2_path, mv3_path)) => {
                        app.handle_extension_downloaded(ext_id.to_string(), mv2_path, mv3_path);
                    }
                    Err(e) => {
                        app.handle_extension_download_error(ext_id.to_string(), e.to_string());
                    }
                }
            }
        } else {
            tracing::error!("Invalid DOWNLOAD_EXTENSION_START header: {}", header);
        }
    } else if header.starts_with("DOWNLOAD_EXTENSION_ERROR:") {
        // Error from server: DOWNLOAD_EXTENSION_ERROR:{ext_id}:{error}
        let parts: Vec<&str> = header
            .strip_prefix("DOWNLOAD_EXTENSION_ERROR:")
            .unwrap_or("")
            .splitn(2, ':')
            .collect();

        if parts.len() >= 2 {
            app.handle_extension_download_error(parts[0].to_string(), parts[1].to_string());
        }
    }
}


#[cfg(test)]
mod cli_tests {
    use super::*;

    #[test]
    fn log_path_uses_env_override() {
        let path = resolve_log_path(Some(std::ffi::OsString::from("/custom/dir/ext.log")));
        assert_eq!(path, std::path::PathBuf::from("/custom/dir/ext.log"));
    }

    #[test]
    fn log_path_defaults_to_temp_dir() {
        let path = resolve_log_path(None);
        assert_eq!(path, std::env::temp_dir().join("ext_analyzer.log"));
    }

    #[test]
    fn empty_log_env_falls_back_to_temp_dir() {
        let path = resolve_log_path(Some(std::ffi::OsString::from("")));
        assert_eq!(path, std::env::temp_dir().join("ext_analyzer.log"));
    }

    #[test]
    fn reset_confirmation_requires_exact_phrase() {
        assert!(is_reset_confirmation("Yes do as I say\n"));
        assert!(is_reset_confirmation("Yes do as I say\r\n"));
        assert!(!is_reset_confirmation("yes do as i say"));
        assert!(!is_reset_confirmation("Yes do as I say!"));
        assert!(!is_reset_confirmation(""));
    }
}
