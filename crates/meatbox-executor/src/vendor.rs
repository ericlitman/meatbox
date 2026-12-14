use meatbox_core::{ContentDigest, MoneyAmount};
use std::collections::{HashMap, HashSet};
use std::sync::Mutex;

#[derive(Clone, Debug, PartialEq)]
pub struct Quote {
    pub item_cost: MoneyAmount,
    pub fee: MoneyAmount,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Charge {
    Paid,
    LostResponse,
    TransientError,
}

pub trait FakeVendor {
    fn vendor_name(&self) -> &str;
    fn quote(&self, index: usize) -> Quote;
    fn charge(&self, key: &ContentDigest, quote: &Quote) -> Charge;
    fn status(&self, key: &ContentDigest) -> Option<bool>;
}

#[derive(Default)]
pub struct VendorHistory {
    pub calls: usize,
    pub attempted: HashSet<ContentDigest>,
    pub paid: HashMap<ContentDigest, Quote>,
}

pub struct InstrumentedFakeVendor {
    pub name: String,
    pub price: Quote,
    pub responses: Vec<Charge>,
    pub history: Mutex<VendorHistory>,
}

impl InstrumentedFakeVendor {
    pub fn new(name: &str, price: Quote, responses: Vec<Charge>) -> Self {
        Self {
            name: name.into(),
            price,
            responses,
            history: Mutex::default(),
        }
    }
}

impl FakeVendor for InstrumentedFakeVendor {
    fn vendor_name(&self) -> &str {
        &self.name
    }

    fn quote(&self, _: usize) -> Quote {
        self.price.clone()
    }

    fn charge(&self, key: &ContentDigest, quote: &Quote) -> Charge {
        let mut history = self.history.lock().unwrap();
        let response = self
            .responses
            .get(history.calls)
            .copied()
            .unwrap_or(Charge::Paid);
        history.calls += 1;
        history.attempted.insert(key.clone());
        if response != Charge::TransientError {
            history
                .paid
                .entry(key.clone())
                .or_insert_with(|| quote.clone());
        }
        response
    }

    fn status(&self, key: &ContentDigest) -> Option<bool> {
        let history = self.history.lock().unwrap();
        history
            .attempted
            .contains(key)
            .then(|| history.paid.contains_key(key))
    }
}
