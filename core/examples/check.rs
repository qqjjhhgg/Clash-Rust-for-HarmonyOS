use std::io::Read;
fn main() -> anyhow::Result<()> {
    let mut data = String::new();
    std::io::stdin().read_to_string(&mut data)?;
    let input: clashrust::config::Input = serde_json::from_str(&data)?;
    let profile = clashrust::config::Profile::parse(&input.yaml)?;
    let supported = profile.proxies.iter().filter(|n| n.supported()).count();
    let total = profile.proxies.len();
    profile.compile(&input)?;
    println!(
        "compiled: supported={supported}, total={total}, sets={}",
        input.sets.len()
    );
    Ok(())
}
