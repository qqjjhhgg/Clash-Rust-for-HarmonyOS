pub mod config;
pub mod engine;
pub mod transport;
#[cfg(unix)]
mod tun;
use anyhow::{Context, Result};
use config::{Input, Profile, Router};

pub fn compile(data: &str) -> Result<Router> {
    let input: Input = serde_json::from_str(data).ok().context("配置数据损坏")?;
    Profile::parse(&input.yaml)?.compile(&input)
}

#[cfg(unix)]
mod ffi {
    use super::*;
    use std::{
        ffi::{CString, c_char},
        sync::Mutex,
        time::Duration,
    };
    use tokio::{runtime::Runtime, task::JoinHandle};
    static RUN: Mutex<Option<(Runtime, JoinHandle<Result<()>>, engine::Engine)>> = Mutex::new(None);

    fn command(op: i32, fd: i32, data: &str) -> Result<String> {
        match op {
            0 => return Ok(Profile::parse(data)?.summary()),
            1 => {
                compile(data)?;
            }
            2 => {
                anyhow::ensure!(fd >= 0, "无效的 VPN 接口");
                let engine = engine::Engine::new(compile(data)?);
                let mut guard = RUN.lock().unwrap();
                anyhow::ensure!(guard.is_none(), "VPN 已启动");
                let runtime = tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(2)
                    .enable_all()
                    .build()?;
                let tun = {
                    let _enter = runtime.enter();
                    unsafe { tun::Tun::duplicate(fd) }?
                };
                let task = runtime.spawn(engine.clone().run(tun));
                *guard = Some((runtime, task, engine));
            }
            3 => {
                if let Some((rt, task, _)) = RUN.lock().unwrap().take() {
                    task.abort();
                    rt.shutdown_timeout(Duration::from_millis(300));
                }
            }
            4 => {
                return Ok(if RUN
                    .lock()
                    .unwrap()
                    .as_ref()
                    .is_some_and(|(_, t, _)| !t.is_finished())
                {
                    "running"
                } else {
                    "stopped"
                }
                .into());
            }
            5..=7 => {
                let guard = RUN.lock().unwrap();
                let (_, _, engine) = guard
                    .as_ref()
                    .filter(|(_, t, _)| !t.is_finished())
                    .context("VPN 未运行")?;
                match op {
                    5 => engine
                        .router
                        .apply(serde_json::from_str(data).ok().context("切换请求无效")?)?,
                    6 => return Ok(engine.router.status()),
                    _ => engine.retest(),
                }
            }
            _ => anyhow::bail!("无效操作"),
        }
        Ok(String::new())
    }

    // N-API supplies a valid UTF-8 buffer for the lifetime of this synchronous call.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn cr_call(op: i32, fd: i32, data: *const u8, len: usize) -> *mut c_char {
        let s = std::panic::catch_unwind(|| {
            if data.is_null() || len > 32 * 1024 * 1024 {
                return "数据为空或过大".to_owned();
            }
            let Ok(text) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(data, len) })
            else {
                return "编码错误".into();
            };
            command(op, fd, text).unwrap_or_else(|e| e.to_string())
        })
        .unwrap_or_else(|_| "内核运行异常".into());
        CString::new(s).unwrap_or_default().into_raw()
    }
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn cr_free(ptr: *mut c_char) {
        if !ptr.is_null() {
            drop(unsafe { CString::from_raw(ptr) });
        }
    }
}

#[cfg(test)]
mod tests;
