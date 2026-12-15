use demo::{sum, product};
#[test]
fn totals(){
    for (a,b,want) in [(3,4,7),(-7,1,-6),(9,0,9)] { assert_eq!(sum(a,b),want); }
}
#[test]
fn products(){
    for (a,b,want) in [(3,4,12),(-7,1,-7),(9,0,0)] { assert_eq!(product(a,b),want); }
}
