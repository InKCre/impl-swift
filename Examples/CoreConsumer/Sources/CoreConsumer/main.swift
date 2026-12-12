import Foundation
import PeerCore

let database = PeerDatabase(applicationVersion: "consumer-example", name: "Independent consumer")
let target = ConnectionTarget(host: "localhost", database: "inkcre", username: "inkcre_core")
try target.validate()
await database.shutdown()
print("PeerCore consumer initialized and closed without App or UI startup")
