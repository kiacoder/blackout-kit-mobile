//! WireGuard & AmneziaWG User-space Engine
//!
//! Configuration scaffolding only; no WireGuard tunnel implementation.
//! Runtime admission must refuse both protocols until integration is verified.

pub struct WireGuardDialer {
    pub server: String,
    pub port: u16,
    pub private_key: String,
    pub public_key: String,
    pub pre_shared_key: Option<String>,
    pub local_address: Vec<String>,
    pub mtu: u16,
    pub is_amnezia: bool,
    pub jc: u16,
    pub jmin: u16,
    pub jmax: u16,
    pub s1: u16,
    pub s2: u16,
    pub h1: u32,
    pub h2: u32,
    pub h3: u32,
    pub h4: u32,
}

/// Named configuration fields for the experimental AWG scaffolding.
pub struct AmneziaOptions {
    pub jc: u16,
    pub jmin: u16,
    pub jmax: u16,
    pub s1: u16,
    pub s2: u16,
    pub h1: u32,
    pub h2: u32,
    pub h3: u32,
    pub h4: u32,
}

impl WireGuardDialer {
    pub fn new_standard(
        server: String,
        port: u16,
        private_key: String,
        public_key: String,
        pre_shared_key: Option<String>,
        local_address: Vec<String>,
        mtu: Option<u16>,
    ) -> Self {
        Self {
            server,
            port,
            private_key,
            public_key,
            pre_shared_key,
            local_address,
            mtu: mtu.unwrap_or(1420),
            is_amnezia: false,
            jc: 0,
            jmin: 0,
            jmax: 0,
            s1: 0,
            s2: 0,
            h1: 0,
            h2: 0,
            h3: 0,
            h4: 0,
        }
    }

    pub fn with_amnezia(mut self, options: AmneziaOptions) -> Self {
        self.is_amnezia = true;
        self.jc = options.jc;
        self.jmin = options.jmin;
        self.jmax = options.jmax;
        self.s1 = options.s1;
        self.s2 = options.s2;
        self.h1 = options.h1;
        self.h2 = options.h2;
        self.h3 = options.h3;
        self.h4 = options.h4;
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn named_amnezia_options_preserve_standard_config_and_fields() {
        let config = WireGuardDialer::new_standard(
            "fixture.invalid".into(),
            51820,
            "private-fixture".into(),
            "public-fixture".into(),
            Some("psk-fixture".into()),
            vec!["192.0.2.1/32".into()],
            None,
        );
        assert!(!config.is_amnezia);
        assert_eq!(config.mtu, 1420);
        let config = config.with_amnezia(AmneziaOptions {
            jc: 1,
            jmin: 2,
            jmax: 3,
            s1: 4,
            s2: 5,
            h1: 6,
            h2: 7,
            h3: 8,
            h4: 9,
        });
        assert!(config.is_amnezia);
        assert_eq!(
            [config.jc, config.jmin, config.jmax, config.s1, config.s2],
            [1, 2, 3, 4, 5]
        );
        assert_eq!([config.h1, config.h2, config.h3, config.h4], [6, 7, 8, 9]);
        assert_eq!(config.server, "fixture.invalid");
        assert_eq!(config.port, 51820);
        assert_eq!(config.mtu, 1420);
        assert_eq!(config.pre_shared_key.as_deref(), Some("psk-fixture"));
        assert_eq!(config.local_address, ["192.0.2.1/32"]);
    }
}
