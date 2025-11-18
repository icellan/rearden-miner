#!/usr/bin/env swift

import Foundation
import Metal
import CryptoKit


// MARK: - Configuration

struct MinerConfig: Codable {
    // Network settings
    var rpcURL: String = "http://localhost:9292"
    var rpcUser: String = "bitcoin"
    var rpcPassword: String = "bitcoin"

    // Mining settings
    var coinbaseAddress: String = "mr8rVpTUDoFZmcKSJPebezc474o8wrieiB"
    var coinbaseMessage: String = "/BiglyWinnings/"

    // GPU Performance Tuning
    var intensity: Int = 18  // Hard-coded to 18 for v2.4.2
    var threadsPerGroup: Int = 256  // 64, 128, 256, 512, 1024
    var numGroups: Int = 4096  // Number of thread groups

    // Power/thermal management
    var maxGPUUsagePercent: Int = 100  // 10-100%
    var thermalThrottle: Bool = true  // Slow down if too hot
    var pauseBetweenBatches: Int = 0  // Milliseconds to pause (0 = no pause)

    // Monitoring
    var showHashrate: Bool = true
    var hashRateInterval: Int = 30  // Seconds between hashrate updates
    var verboseLogging: Bool = true
    var quietMode: Bool = false  // Only show found blocks, no progress updates

    static func load(from path: String? = nil) -> MinerConfig {
        let configPath = path ?? "rearden-miner-config.json"
        if FileManager.default.fileExists(atPath: configPath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
           let config = try? JSONDecoder().decode(MinerConfig.self, from: data) {
            return config
        }
        return MinerConfig()
    }

    func save(to path: String? = nil) throws {
        let configPath = path ?? "rearden-miner-config.json"
        let data = try JSONEncoder().encode(self)
        try data.write(to: URL(fileURLWithPath: configPath))
    }
}

// MARK: - Helper Extensions

extension Data {
    func sha256() -> Data {
        Data(SHA256.hash(data: self))
    }
}

// MARK: - Base58 Address Decoder

extension String {
    // Base58 alphabet (Bitcoin uses this specific ordering)
    private static let base58Alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

    // Decode Base58Check encoded address to get the pubkey hash
    func decodeBitcoinAddress() -> Data? {
        // Base58 decode
        var result = Data()
        var num = [UInt8](repeating: 0, count: 25) // Max size for a Bitcoin address

        for char in self {
            guard let digitValue = String.base58Alphabet.firstIndex(of: char) else {
                return nil
            }

            var carry = String.base58Alphabet.distance(from: String.base58Alphabet.startIndex, to: digitValue)
            for j in (0..<num.count).reversed() {
                carry += 58 * Int(num[j])
                num[j] = UInt8(carry % 256)
                carry /= 256
            }

            if carry != 0 {
                return nil
            }
        }

        // Count leading zeros in base58
        var leadingZeros = 0
        for char in self {
            if char == "1" {
                leadingZeros += 1
            } else {
                break
            }
        }

        // Find where the number actually starts
        var startIndex = 0
        for i in 0..<num.count {
            if num[i] != 0 {
                startIndex = i
                break
            }
        }

        // Build result with leading zeros and the decoded number
        result = Data(repeating: 0, count: leadingZeros)
        result.append(contentsOf: num[startIndex...])

        // Verify checksum (last 4 bytes)
        if result.count < 25 {
            return nil
        }

        let payload = result[0..<(result.count - 4)]
        let checksum = result[(result.count - 4)...]

        // Calculate expected checksum
        let hash1 = payload.sha256()
        let hash2 = hash1.sha256()
        let expectedChecksum = hash2[0..<4]

        if checksum != expectedChecksum {
            return nil
        }

        // Return the pubkey hash (bytes 1-21, skipping the version byte)
        if payload.count >= 21 {
            return Data(payload[1..<21])
        }

        return nil
    }
}

// MARK: - RPC Client

class RPCClient {
    let config: MinerConfig

    init(config: MinerConfig) {
        self.config = config
    }

    func rpcCall(_ method: String, params: [Any] = []) async throws -> Any? {
        guard let url = URL(string: config.rpcURL) else {
            throw NSError(domain: "RPC", code: -1, userInfo: ["message": "Invalid URL"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Basic auth
        let authString = "\(config.rpcUser):\(config.rpcPassword)"
        if let authData = authString.data(using: .utf8) {
            let authBase64 = authData.base64EncodedString()
            request.setValue("Basic \(authBase64)", forHTTPHeaderField: "Authorization")
        }

        // RPC request
        let rpcRequest: [String: Any] = [
            "jsonrpc": "2.0",
            "id": method,
            "method": method,
            "params": params
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: rpcRequest)

        // Configure session with timeout
        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = 30.0  // 30 second timeout
        sessionConfig.timeoutIntervalForResource = 60.0
        let session = URLSession(configuration: sessionConfig)

        let (data, _) = try await session.data(for: request)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]

        if let error = json["error"] as? [String: Any] {
            throw NSError(domain: "RPC", code: -1, userInfo: ["message": error["message"] ?? "Unknown error"])
        }

        return json["result"]
    }

    func getMiningCandidate() async throws -> [String: Any] {
        let result = try await rpcCall("getminingcandidate", params: [])
        return result as? [String: Any] ?? [:]
    }

    func getBlockchainInfo() async throws -> [String: Any] {
        let result = try await rpcCall("getblockchaininfo", params: [])
        return result as? [String: Any] ?? [:]
    }

    func submitSolution(candidateId: String, nonce: UInt32, coinbase: String, time: UInt32? = nil) async throws -> (success: Bool, message: String?) {
        var params: [String: Any] = [
            "id": candidateId,
            "nonce": nonce,
            "coinbase": coinbase
        ]
        if let time = time {
            params["time"] = time
        }

        do {
            let result = try await rpcCall("submitminingsolution", params: [params])
            let success = result as? Bool ?? false
            return (success, nil)
        } catch {
            // Extract the error message from the NSError
            let nsError = error as NSError
            if let message = nsError.userInfo["message"] as? String {
                return (false, message)
            }
            return (false, error.localizedDescription)
        }
    }
}

// MARK: - SHA256 Midstate Calculator

struct SHA256Midstate {
    // Compute SHA256 midstate for first 64 bytes of block header
    static func computeMidstate(header: Data) -> [UInt32] {
        precondition(header.count >= 64, "Header must be at least 64 bytes")

        // SHA256 initial hash values
        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
        ]

        // Convert first 64 bytes to 16 uint32 words (big-endian)
        var w = [UInt32](repeating: 0, count: 64)
        for i in 0..<16 {
            let offset = i * 4
            w[i] = (UInt32(header[offset]) << 24) |
                   (UInt32(header[offset + 1]) << 16) |
                   (UInt32(header[offset + 2]) << 8) |
                   UInt32(header[offset + 3])
        }

        // SHA256 constants
        let K: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5,
            0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
            0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
            0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
            0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
            0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
            0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
            0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
            0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
        ]

        // Extend the message schedule
        for i in 16..<64 {
            let s0 = ((w[i-15] >> 7) | (w[i-15] << 25)) ^ ((w[i-15] >> 18) | (w[i-15] << 14)) ^ (w[i-15] >> 3)
            let s1 = ((w[i-2] >> 17) | (w[i-2] << 15)) ^ ((w[i-2] >> 19) | (w[i-2] << 13)) ^ (w[i-2] >> 10)
            w[i] = w[i-16] &+ s0 &+ w[i-7] &+ s1
        }

        // Compression function
        var a = h[0], b = h[1], c = h[2], d = h[3]
        var e = h[4], f = h[5], g = h[6], hh = h[7]

        for i in 0..<64 {
            let S1 = ((e >> 6) | (e << 26)) ^ ((e >> 11) | (e << 21)) ^ ((e >> 25) | (e << 7))
            let ch = (e & f) ^ (~e & g)
            let temp1 = hh &+ S1 &+ ch &+ K[i] &+ w[i]
            let S0 = ((a >> 2) | (a << 30)) ^ ((a >> 13) | (a << 19)) ^ ((a >> 22) | (a << 10))
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let temp2 = S0 &+ maj

            hh = g
            g = f
            f = e
            e = d &+ temp1
            d = c
            c = b
            b = a
            a = temp1 &+ temp2
        }

        // Add compressed chunk to current hash value
        h[0] = h[0] &+ a
        h[1] = h[1] &+ b
        h[2] = h[2] &+ c
        h[3] = h[3] &+ d
        h[4] = h[4] &+ e
        h[5] = h[5] &+ f
        h[6] = h[6] &+ g
        h[7] = h[7] &+ hh

        return h
    }
}

// MARK: - GPU Miner

class GPUMiner {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pipeline: MTLComputePipelineState
    var config: MinerConfig
    let rpcClient: RPCClient

    // Buffers - MODIFIED for midstate
    let midstateBuffer: MTLBuffer      // 32 bytes (8 x uint32)
    let headerTailBuffer: MTLBuffer    // 16 bytes (bytes 64-79)
    let foundBuffer: MTLBuffer
    let nonceBuffer: MTLBuffer
    let targetBuffer: MTLBuffer

    // Stats
    var totalHashes: UInt64 = 0
    var startTime = Date()
    var lastHashRateTime = Date()
    var lastHashCount: UInt64 = 0

    init(config: MinerConfig) throws {
        self.config = config
        self.rpcClient = RPCClient(config: config)

        // Get GPU device
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw NSError(domain: "GPU", code: -1, userInfo: ["message": "Metal not supported"])
        }
        self.device = device

        guard let commandQueue = device.makeCommandQueue() else {
            throw NSError(domain: "GPU", code: -1, userInfo: ["message": "Failed to create command queue"])
        }
        self.commandQueue = commandQueue

        // Compile shader
        let library = try device.makeLibrary(source: GPUMiner.shaderSource, options: nil)
        guard let kernel = library.makeFunction(name: "mine_sha256d_midstate") else {
            throw NSError(domain: "GPU", code: -1, userInfo: ["message": "Kernel not found"])
        }

        self.pipeline = try device.makeComputePipelineState(function: kernel)

        // Create buffers - MODIFIED for midstate
        self.midstateBuffer = device.makeBuffer(length: 32, options: .storageModeShared)!      // 8 x uint32
        self.headerTailBuffer = device.makeBuffer(length: 16, options: .storageModeShared)!   // bytes 64-79
        self.foundBuffer = device.makeBuffer(length: 4, options: .storageModeShared)!
        self.nonceBuffer = device.makeBuffer(length: 4, options: .storageModeShared)!
        self.targetBuffer = device.makeBuffer(length: 32, options: .storageModeShared)!

    }

    func createCoinbaseTransaction(value: Int64, height: Int) -> Data {
        var tx = Data()

        // Version
        tx.append(contentsOf: withUnsafeBytes(of: UInt32(1).littleEndian) { Data($0) })

        // Input count
        tx.append(0x01)

        // Coinbase input
        tx.append(Data(repeating: 0, count: 32))  // Null hash
        tx.append(contentsOf: [0xff, 0xff, 0xff, 0xff])  // Index

        // Script signature with height and message
        var scriptSig = Data()

        // Encode height (BIP34)
        if height <= 16 {
            scriptSig.append(UInt8(0x50 + height))
        } else if height <= 0x7f {
            scriptSig.append(0x01)
            scriptSig.append(UInt8(height))
        } else if height <= 0x7fff {
            scriptSig.append(0x02)
            scriptSig.append(contentsOf: withUnsafeBytes(of: UInt16(height).littleEndian) { Data($0) })
        } else {
            scriptSig.append(0x03)
            let heightBytes = withUnsafeBytes(of: UInt32(height).littleEndian) { Data($0) }
            scriptSig.append(heightBytes[0..<3])
        }

        // Add coinbase message
        if let messageData = config.coinbaseMessage.data(using: .utf8) {
            scriptSig.append(messageData)
        }

        // Add script length
        if scriptSig.count < 0xfd {
            tx.append(UInt8(scriptSig.count))
        } else {
            tx.append(0xfd)
            tx.append(contentsOf: withUnsafeBytes(of: UInt16(scriptSig.count).littleEndian) { Data($0) })
        }
        tx.append(scriptSig)

        // Sequence
        tx.append(contentsOf: [0xff, 0xff, 0xff, 0xff])

        // Output count
        tx.append(0x01)

        // Output value
        tx.append(contentsOf: withUnsafeBytes(of: value.littleEndian) { Data($0) })

        // Output script (P2PKH)
        guard let pubkeyHash = config.coinbaseAddress.decodeBitcoinAddress() else {
            print("⚠️ Warning: Invalid coinbase address, using fallback")
            let fallbackHash = Data(hexString: "747b64ab6f33829140e56967464d9e1ed8336b77")!
            var outputScript = Data()
            outputScript.append(contentsOf: [0x76, 0xa9, 0x14])
            outputScript.append(fallbackHash)
            outputScript.append(contentsOf: [0x88, 0xac])
            tx.append(UInt8(outputScript.count))
            tx.append(outputScript)
            tx.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
            return tx
        }
        var outputScript = Data()
        outputScript.append(contentsOf: [0x76, 0xa9, 0x14])
        outputScript.append(pubkeyHash)
        outputScript.append(contentsOf: [0x88, 0xac])

        tx.append(UInt8(outputScript.count))
        tx.append(outputScript)

        // Locktime
        tx.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        return tx
    }

    func createCoinbaseTransactionWithExtraNonce(value: Int64, height: Int, extraNonce: UInt32) -> Data {
        var tx = Data()

        // Version
        tx.append(contentsOf: withUnsafeBytes(of: UInt32(1).littleEndian) { Data($0) })

        // Input count
        tx.append(0x01)

        // Coinbase input
        tx.append(Data(repeating: 0, count: 32))
        tx.append(contentsOf: [0xff, 0xff, 0xff, 0xff])

        // Script signature with height, message, and ExtraNonce
        var scriptSig = Data()

        // Encode height (BIP34)
        if height <= 16 {
            scriptSig.append(UInt8(0x50 + height))
        } else if height <= 0x7f {
            scriptSig.append(0x01)
            scriptSig.append(UInt8(height))
        } else if height <= 0x7fff {
            scriptSig.append(0x02)
            scriptSig.append(contentsOf: withUnsafeBytes(of: UInt16(height).littleEndian) { Data($0) })
        } else {
            scriptSig.append(0x03)
            let heightBytes = withUnsafeBytes(of: UInt32(height).littleEndian) { Data($0) }
            scriptSig.append(heightBytes[0..<3])
        }

        // Add coinbase message
        if let messageData = config.coinbaseMessage.data(using: .utf8) {
            scriptSig.append(messageData)
        }

        // Add ExtraNonce (4 bytes)
        scriptSig.append(contentsOf: withUnsafeBytes(of: extraNonce.littleEndian) { Data($0) })

        // Add script length
        if scriptSig.count < 0xfd {
            tx.append(UInt8(scriptSig.count))
        } else {
            tx.append(0xfd)
            tx.append(contentsOf: withUnsafeBytes(of: UInt16(scriptSig.count).littleEndian) { Data($0) })
        }
        tx.append(scriptSig)

        // Sequence
        tx.append(contentsOf: [0xff, 0xff, 0xff, 0xff])

        // Output count
        tx.append(0x01)

        // Output value
        tx.append(contentsOf: withUnsafeBytes(of: value.littleEndian) { Data($0) })

        // Output script (P2PKH)
        guard let pubkeyHash = config.coinbaseAddress.decodeBitcoinAddress() else {
            print("⚠️ Warning: Invalid coinbase address, using fallback")
            let fallbackHash = Data(hexString: "747b64ab6f33829140e56967464d9e1ed8336b77")!
            var outputScript = Data()
            outputScript.append(contentsOf: [0x76, 0xa9, 0x14])
            outputScript.append(fallbackHash)
            outputScript.append(contentsOf: [0x88, 0xac])
            tx.append(UInt8(outputScript.count))
            tx.append(outputScript)
            tx.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
            return tx
        }
        var outputScript = Data()
        outputScript.append(contentsOf: [0x76, 0xa9, 0x14])
        outputScript.append(pubkeyHash)
        outputScript.append(contentsOf: [0x88, 0xac])

        tx.append(UInt8(outputScript.count))
        tx.append(outputScript)

        // Locktime
        tx.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        return tx
    }

    func buildBlockHeader(template: [String: Any], merkleRoot: Data, time: UInt32, nonce: UInt32 = 0) -> Data {
        var header = Data()

        // Version
        if let versionNum = template["version"] as? Int {
            let version = UInt32(versionNum)
            header.append(contentsOf: withUnsafeBytes(of: version.littleEndian) { Data($0) })
        } else {
            let version: UInt32 = 2
            header.append(contentsOf: withUnsafeBytes(of: version.littleEndian) { Data($0) })
        }

        // Previous block hash
        if let prevHashHex = template["prevhash"] as? String,
           let prevHash = Data(hexString: prevHashHex) {
            header.append(Data(prevHash.reversed()))
        } else {
            header.append(Data(repeating: 0, count: 32))
        }

        // Merkle root
        header.append(merkleRoot)

        // Time
        header.append(contentsOf: withUnsafeBytes(of: time.littleEndian) { Data($0) })

        // Bits
        if let bitsHex = template["nBits"] as? String,
           let bits = UInt32(bitsHex, radix: 16) {
            header.append(contentsOf: withUnsafeBytes(of: bits.littleEndian) { Data($0) })
        } else {
            header.append(contentsOf: [0xff, 0xff, 0x00, 0x1d])
        }

        // Nonce
        header.append(contentsOf: withUnsafeBytes(of: nonce.littleEndian) { Data($0) })

        return header
    }

    func bitsToTarget(_ bitsHex: String) -> Data {
        guard let bits = UInt32(bitsHex, radix: 16) else {
            return Data(repeating: 0xff, count: 32)
        }

        let exponent = Int((bits >> 24) & 0xff)
        let coefficient = bits & 0xffffff

        var target = Data(repeating: 0, count: 32)

        if exponent <= 3 {
            let shift = 8 * (3 - exponent)
            let value = UInt32(coefficient) >> shift
            target[31] = UInt8(value & 0xff)
            target[30] = UInt8((value >> 8) & 0xff)
            target[29] = UInt8((value >> 16) & 0xff)
        } else {
            let zerosAfter = Int(exponent) - 3
            let position = 32 - zerosAfter - 3

            if position >= 0 && position < 32 {
                if position < 32 {
                    target[position] = UInt8((coefficient >> 16) & 0xff)
                }
                if position + 1 < 32 {
                    target[position + 1] = UInt8((coefficient >> 8) & 0xff)
                }
                if position + 2 < 32 {
                    target[position + 2] = UInt8(coefficient & 0xff)
                }
            }
        }

        // Reverse for direct GPU comparison
        return Data(target.reversed())
    }

    func calculateMerkleRootWithProof(coinbaseHash: Data, merkleProof: [String]) -> Data {
        var currentHash = coinbaseHash
        var currentPosition = 0

        for (_, branchHex) in merkleProof.enumerated() {
            guard let branchHashDisplay = Data(hexString: branchHex) else {
                continue
            }

            let branchHash = Data(branchHashDisplay.reversed())

            var combined = Data()

            if currentPosition % 2 == 0 {
                combined.append(currentHash)
                combined.append(branchHash)
            } else {
                combined.append(branchHash)
                combined.append(currentHash)
            }

            let firstHash = SHA256.hash(data: combined)
            currentHash = Data(SHA256.hash(data: Data(firstHash)))

            currentPosition = currentPosition >> 1
        }

        return currentHash
    }

    func mineWithExtraNonce(template: [String: Any], extraNonce: UInt32) async -> (nonce: UInt32, time: UInt32, coinbaseTx: Data, merkleRoot: Data)? {
        let height = template["height"] as? Int ?? 0
        let coinbaseValue = template["coinbaseValue"] as? Int64 ?? 5000000000

        // Create coinbase transaction with ExtraNonce
        let coinbaseTx = createCoinbaseTransactionWithExtraNonce(value: coinbaseValue, height: height, extraNonce: extraNonce)
        let firstHash = SHA256.hash(data: coinbaseTx)
        let coinbaseHash = SHA256.hash(data: Data(firstHash))

        // Calculate merkle root
        let merkleRoot: Data
        if let merkleProof = template["merkleProof"] as? [String], !merkleProof.isEmpty {
            merkleRoot = calculateMerkleRootWithProof(coinbaseHash: Data(coinbaseHash), merkleProof: merkleProof)
        } else {
            merkleRoot = Data(coinbaseHash)
        }

        // Use time from template
        var currentTime: UInt32
        if let templateTime = template["time"] as? Int {
            currentTime = UInt32(templateTime)
        } else {
            currentTime = UInt32(Date().timeIntervalSince1970)
            if let minTime = template["mintime"] as? Int {
                currentTime = max(currentTime, UInt32(minTime))
            }
        }

        // Build block header
        let header = buildBlockHeader(template: template, merkleRoot: merkleRoot, time: currentTime, nonce: 0)

        // MIDSTATE OPTIMIZATION: Compute midstate for first 64 bytes
        let midstate = SHA256Midstate.computeMidstate(header: header)

        // Copy midstate to GPU buffer
        midstate.withUnsafeBytes { bytes in
            midstateBuffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: 32)
        }

        // Copy last 16 bytes (64-79) to header tail buffer (WITHOUT nonce yet, GPU will add it)
        header[64..<76].withUnsafeBytes { bytes in
            headerTailBuffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: 12)
        }

        // Set target
        let nBitsHex = template["nBits"] as? String ?? "1d00ffff"
        let targetData = bitsToTarget(nBitsHex)

        if !config.quietMode && extraNonce == 0 {
            print("     nBits: 0x\(nBitsHex)")
            print("     Midstate computed for first 64 bytes")
        }

        targetData.withUnsafeBytes { bytes in
            targetBuffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: 32)
        }

        // Calculate batch size
        let scaledGroups = config.numGroups * (1 << (config.intensity - 16))
        let batchSize = UInt32(config.threadsPerGroup * scaledGroups)

        var startNonce: UInt32 = 0

        while startNonce < UInt32.max - batchSize {
            var foundResult: (nonce: UInt32, time: UInt32, coinbaseTx: Data, merkleRoot: Data)? = nil

            autoreleasepool {
                let computeStartTime = Date()

                // Reset found flag
                foundBuffer.contents().bindMemory(to: UInt32.self, capacity: 1).pointee = 0

                // Create command buffer
                let commandBuffer = commandQueue.makeCommandBuffer()!
                let encoder = commandBuffer.makeComputeCommandEncoder()!

                encoder.setComputePipelineState(pipeline)
                encoder.setBuffer(midstateBuffer, offset: 0, index: 0)
                encoder.setBuffer(headerTailBuffer, offset: 0, index: 1)
                encoder.setBuffer(foundBuffer, offset: 0, index: 2)
                encoder.setBuffer(nonceBuffer, offset: 0, index: 3)
                encoder.setBuffer(targetBuffer, offset: 0, index: 4)
                encoder.setBytes(&startNonce, length: 4, index: 5)

                encoder.dispatchThreadgroups(
                    MTLSize(width: scaledGroups, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: config.threadsPerGroup, height: 1, depth: 1)
                )

                encoder.endEncoding()
                commandBuffer.commit()
                commandBuffer.waitUntilCompleted()

                // GPU throttling
                let computeTime = Date().timeIntervalSince(computeStartTime)
                if config.maxGPUUsagePercent < 100 {
                    let pauseTime = computeTime * Double(100 - config.maxGPUUsagePercent) / Double(config.maxGPUUsagePercent)
                    if pauseTime > 0 {
                        Thread.sleep(forTimeInterval: pauseTime)
                    }
                }

                // Update stats
                totalHashes += UInt64(batchSize)

                // Check if found
                if foundBuffer.contents().bindMemory(to: UInt32.self, capacity: 1).pointee != 0 {
                    let nonce = nonceBuffer.contents().bindMemory(to: UInt32.self, capacity: 1).pointee
                    foundResult = (nonce, currentTime, coinbaseTx, merkleRoot)
                    return
                }
            }

            if let result = foundResult {
                return result
            }

            startNonce = startNonce &+ batchSize
        }

        if !config.quietMode {
            print("     ⏭️  Completed full nonce space - no solution found")
        }
        return nil
    }

    func formatHashRate(_ hashesPerSecond: Double) -> String {
        if hashesPerSecond >= 1e12 {
            return String(format: "%.2f TH/s", hashesPerSecond / 1e12)
        } else if hashesPerSecond >= 1e9 {
            return String(format: "%.2f GH/s", hashesPerSecond / 1e9)
        } else if hashesPerSecond >= 1e6 {
            return String(format: "%.2f MH/s", hashesPerSecond / 1e6)
        } else if hashesPerSecond >= 1e3 {
            return String(format: "%.2f KH/s", hashesPerSecond / 1e3)
        } else {
            return String(format: "%.0f H/s", hashesPerSecond)
        }
    }

    func formatNumber(_ num: UInt64) -> String {
        if num >= 1_000_000_000 {
            return String(format: "%.2fB", Double(num) / 1_000_000_000)
        } else if num >= 1_000_000 {
            return String(format: "%.2fM", Double(num) / 1_000_000)
        } else if num >= 1_000 {
            return String(format: "%.2fK", Double(num) / 1_000)
        } else {
            return "\(num)"
        }
    }

    func start() async {
        var lastHashRate: Double = 0
        var miningStartTime = Date()
        var totalHashesInBlock: UInt64 = 0
        var currentHeight: Int = -1

        while true {
            do {
                let template = try await rpcClient.getMiningCandidate()
                let height = template["height"] as? Int ?? 0

                if height != currentHeight {
                    if totalHashesInBlock > 0 {
                        let elapsed = Date().timeIntervalSince(miningStartTime)
                        if elapsed > 0 {
                            lastHashRate = Double(totalHashesInBlock) / elapsed
                        }
                    }

                    if lastHashRate > 0 {
                        print("\n⛏️  Mining block \(height) at \(formatHashRate(lastHashRate)).", terminator: "")
                    } else {
                        print("\n⛏️  Mining block \(height).", terminator: "")
                    }
                    fflush(stdout)

                    currentHeight = height
                    miningStartTime = Date()
                    totalHashesInBlock = 0
                } else {
                    // New candidate for same height - no output
                    fflush(stdout)
                }

                var extraNonce: UInt32 = 0
                var foundSolution = false

                while !foundSolution {
                    if let (nonce, time, coinbaseTx, merkleRoot) = await mineWithExtraNonce(template: template, extraNonce: extraNonce) {
                        let header = buildBlockHeader(template: template, merkleRoot: merkleRoot, time: time, nonce: nonce)

                        var block = header
                        block.append(0x01)
                        block.append(coinbaseTx)

                        if let candidateId = template["id"] as? String {
                            let (success, message) = try await rpcClient.submitSolution(
                                candidateId: candidateId,
                                nonce: nonce,
                                coinbase: coinbaseTx.hexString(),
                                time: time
                            )
                            if success {
                                print(" ✅")
                            } else {
                                if let msg = message {
                                    if msg.contains("stale") || msg.contains("already exists") {
                                        print(" ❌")
                                    } else {
                                        print("\n❌ Block rejected - \(msg)")
                                    }
                                } else {
                                    print(" ❌")
                                }
                            }
                        }
                        foundSolution = true
                        break
                    } else {
                        totalHashesInBlock += UInt64(UInt32.max)
                        print(".", terminator: "")
                        fflush(stdout)
                    }

                    extraNonce += 1

                    if !config.quietMode {
                        print("   📝 Completed ExtraNonce \(extraNonce - 1), getting fresh template...")
                    }
                    break
                }

            } catch {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    // MIDSTATE-OPTIMIZED Metal shader
    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    // SHA256 constants
    constant uint32_t K[64] = {
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5,
        0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
        0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
        0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
        0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
        0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
        0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
        0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    };

    #define ROR(x, n) ((x >> n) | (x << (32 - n)))
    #define CH(x, y, z) ((x & y) ^ (~x & z))
    #define MAJ(x, y, z) ((x & y) ^ (x & z) ^ (y & z))
    #define SIGMA0(x) (ROR(x, 2) ^ ROR(x, 13) ^ ROR(x, 22))
    #define SIGMA1(x) (ROR(x, 6) ^ ROR(x, 11) ^ ROR(x, 25))
    #define GAMMA0(x) (ROR(x, 7) ^ ROR(x, 18) ^ (x >> 3))
    #define GAMMA1(x) (ROR(x, 17) ^ ROR(x, 19) ^ (x >> 10))

    kernel void mine_sha256d_midstate(
        device const uint32_t* midstate [[buffer(0)]],      // 8 x uint32 (32 bytes)
        device const uint8_t* header_tail [[buffer(1)]],    // 12 bytes (64-75, no nonce)
        device atomic_uint* found [[buffer(2)]],
        device uint32_t* result_nonce [[buffer(3)]],
        device const uint8_t* target [[buffer(4)]],
        constant uint32_t& start_nonce [[buffer(5)]],
        uint tid [[thread_position_in_grid]]
    ) {
        // Early exit if solution found
        if (atomic_load_explicit(found, memory_order_relaxed) != 0) {
            return;
        }

        uint32_t nonce = start_nonce + tid;

        // Load midstate (pre-computed first 64 bytes)
        uint32_t h[8];
        for (int i = 0; i < 8; i++) {
            h[i] = midstate[i];
        }

        uint32_t w[64];

        // Build second block (bytes 64-79 + padding)
        // Read bytes 64-75 (12 bytes)
        for (int i = 0; i < 3; i++) {
            uint32_t idx = i * 4;
            w[i] = (uint32_t(header_tail[idx]) << 24) |
                   (uint32_t(header_tail[idx + 1]) << 16) |
                   (uint32_t(header_tail[idx + 2]) << 8) |
                   uint32_t(header_tail[idx + 3]);
        }

        // Add nonce at w[3] (bytes 76-79) - little-endian
        w[3] = ((nonce & 0xff) << 24) |
               ((nonce & 0xff00) << 8) |
               ((nonce & 0xff0000) >> 8) |
               ((nonce >> 24) & 0xff);

        // Padding for 80-byte input
        w[4] = 0x80000000;
        for (int i = 5; i < 15; i++) w[i] = 0;
        w[15] = 640;  // 80 bytes * 8 bits

        // Extend message schedule
        for (int i = 16; i < 64; i++) {
            w[i] = GAMMA1(w[i-2]) + w[i-7] + GAMMA0(w[i-15]) + w[i-16];
        }

        // Compression function (SIMD + Loop Unrolled x4)
        uint32_t a = h[0], b = h[1], c = h[2], d = h[3];
        uint32_t e = h[4], f = h[5], g = h[6], hh = h[7];

        // Manual unrolling by 4 (Metal doesn't support macro token pasting well)
        for (int i = 0; i < 64; i += 4) {
            uint32_t t1, t2;

            t1 = hh + SIGMA1(e) + CH(e, f, g) + K[i] + w[i];
            t2 = SIGMA0(a) + MAJ(a, b, c);
            hh = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;

            t1 = hh + SIGMA1(e) + CH(e, f, g) + K[i+1] + w[i+1];
            t2 = SIGMA0(a) + MAJ(a, b, c);
            hh = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;

            t1 = hh + SIGMA1(e) + CH(e, f, g) + K[i+2] + w[i+2];
            t2 = SIGMA0(a) + MAJ(a, b, c);
            hh = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;

            t1 = hh + SIGMA1(e) + CH(e, f, g) + K[i+3] + w[i+3];
            t2 = SIGMA0(a) + MAJ(a, b, c);
            hh = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;
        }

        // SIMD addition for final hash update
        uint4 h_low = uint4(h[0], h[1], h[2], h[3]);
        uint4 temp_low = uint4(a, b, c, d);
        h_low += temp_low;
        h[0] = h_low.x; h[1] = h_low.y; h[2] = h_low.z; h[3] = h_low.w;

        uint4 h_high = uint4(h[4], h[5], h[6], h[7]);
        uint4 temp_high = uint4(e, f, g, hh);
        h_high += temp_high;
        h[4] = h_high.x; h[5] = h_high.y; h[6] = h_high.z; h[7] = h_high.w;

        // Second SHA256 (hash of hash) - SIMD optimized data loading
        uint4 w_low = uint4(h[0], h[1], h[2], h[3]);
        w[0] = w_low.x; w[1] = w_low.y; w[2] = w_low.z; w[3] = w_low.w;
        uint4 w_high = uint4(h[4], h[5], h[6], h[7]);
        w[4] = w_high.x; w[5] = w_high.y; w[6] = w_high.z; w[7] = w_high.w;
        w[8] = 0x80000000;
        for (int i = 9; i < 15; i++) w[i] = 0;
        w[15] = 256;

        // SIMD initialization of SHA256 constants
        uint4 h_init_low = uint4(0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a);
        h[0] = h_init_low.x; h[1] = h_init_low.y; h[2] = h_init_low.z; h[3] = h_init_low.w;
        uint4 h_init_high = uint4(0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19);
        h[4] = h_init_high.x; h[5] = h_init_high.y; h[6] = h_init_high.z; h[7] = h_init_high.w;

        for (int i = 16; i < 64; i++) {
            w[i] = GAMMA1(w[i-2]) + w[i-7] + GAMMA0(w[i-15]) + w[i-16];
        }

        a = h[0]; b = h[1]; c = h[2]; d = h[3];
        e = h[4]; f = h[5]; g = h[6]; hh = h[7];

        // Manual unrolling by 4 for second SHA256
        for (int i = 0; i < 64; i += 4) {
            uint32_t t1, t2;

            t1 = hh + SIGMA1(e) + CH(e, f, g) + K[i] + w[i];
            t2 = SIGMA0(a) + MAJ(a, b, c);
            hh = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;

            t1 = hh + SIGMA1(e) + CH(e, f, g) + K[i+1] + w[i+1];
            t2 = SIGMA0(a) + MAJ(a, b, c);
            hh = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;

            t1 = hh + SIGMA1(e) + CH(e, f, g) + K[i+2] + w[i+2];
            t2 = SIGMA0(a) + MAJ(a, b, c);
            hh = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;

            t1 = hh + SIGMA1(e) + CH(e, f, g) + K[i+3] + w[i+3];
            t2 = SIGMA0(a) + MAJ(a, b, c);
            hh = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;
        }

        // SIMD addition for final hash update
        h_low = uint4(h[0], h[1], h[2], h[3]);
        temp_low = uint4(a, b, c, d);
        h_low += temp_low;
        h[0] = h_low.x; h[1] = h_low.y; h[2] = h_low.z; h[3] = h_low.w;

        h_high = uint4(h[4], h[5], h[6], h[7]);
        temp_high = uint4(e, f, g, hh);
        h_high += temp_high;
        h[4] = h_high.x; h[5] = h_high.y; h[6] = h_high.z; h[7] = h_high.w;

        // Early termination: Quick check of most significant bytes
        // Most hashes fail early, so check last byte first (reversed format)
        uint8_t h7_msb = (h[7] >> 24) & 0xff;
        if (h7_msb > target[31]) {
            return;  // Hash too high, exit early
        }

        // Convert to bytes for comparison
        uint8_t hash_bytes[32];
        for (int i = 0; i < 8; i++) {
            hash_bytes[i*4] = (h[i] >> 24) & 0xff;
            hash_bytes[i*4+1] = (h[i] >> 16) & 0xff;
            hash_bytes[i*4+2] = (h[i] >> 8) & 0xff;
            hash_bytes[i*4+3] = h[i] & 0xff;
        }

        // Compare with target (both in reversed format)
        bool hash_meets_target = true;
        for (int i = 31; i >= 0; i--) {
            if (hash_bytes[i] < target[i]) {
                break;
            } else if (hash_bytes[i] > target[i]) {
                hash_meets_target = false;
                break;
            }
        }

        if (hash_meets_target) {
            uint old = atomic_exchange_explicit(found, 1, memory_order_relaxed);
            if (old == 0) {
                result_nonce[0] = nonce;
            }
            return;
        }
    }
    """
}

// MARK: - Helper Extensions

extension Data {
    init?(hexString: String) {
        let len = hexString.count / 2
        var data = Data(capacity: len)
        var i = hexString.startIndex
        for _ in 0..<len {
            let j = hexString.index(i, offsetBy: 2)
            let bytes = hexString[i..<j]
            if var num = UInt8(bytes, radix: 16) {
                data.append(&num, count: 1)
            } else {
                return nil
            }
            i = j
        }
        self = data
    }

    func hexString() -> String {
        return map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Main

struct GPUMinerApp {
    static func run() async {
        print("⚡ Rearden Metal GPU Miner for Teranode")
        print("   Version: 2.4.6 (All Optimizations)")
        fflush(stdout)

        var config = MinerConfig.load()

        if !FileManager.default.fileExists(atPath: "rearden-miner-config.json") {
            try? config.save()
            print("📝 Created default config: rearden-miner-config.json")
        }

        let args = CommandLine.arguments
        for i in 1..<args.count {
            let arg = args[i]
            switch arg {
            case "--intensity", "-i":
                if i + 1 < args.count {
                    _ = args[i + 1]
                }
            case "--gpu-usage", "-g":
                if i + 1 < args.count, let value = Int(args[i + 1]) {
                    config.maxGPUUsagePercent = min(100, max(10, value))
                }
            case "--address", "-a":
                if i + 1 < args.count {
                    config.coinbaseAddress = args[i + 1]
                }
            case "--help", "-h":
                print("""

                Usage: gpu-miner [options]

                Options:
                  -i, --intensity <8-24>     Mining intensity (default: 18)
                  -g, --gpu-usage <10-100>   Max GPU usage % (default: 100)
                  -a, --address <addr>       Mining address
                  -h, --help                 Show this help

                Config file: rearden-miner-config.json
                """)
                return
            default:
                break
            }
        }

        do {
            let miner = try GPUMiner(config: config)
            let device = miner.device

            print("Priming forge")
            print("   Device: \(device.name)")
            print("   GPU Max usage: \(config.maxGPUUsagePercent)%")
            print("   Miner address: \(config.coinbaseAddress)")
            print("   Teranode RPC endpoint: \(config.rpcURL)")
            print("   SHA256 Midstate: ENABLED")
            print("   SIMD Vectorization: ENABLED")
            print("   Loop Unrolling: 4x")
            print("   Early Termination: ENABLED")
            print("Forge is at temp, smelting headers")
            print("\n🚀 Rearden Miner is running")
            fflush(stdout)

            await miner.start()
        } catch {
            print("❌ Failed to start miner: \(error)")
            fflush(stdout)
        }
    }
}

struct AsyncRunner {
    static func run() {
        let semaphore = DispatchSemaphore(value: 0)

        Task {
            await GPUMinerApp.run()
            semaphore.signal()
        }

        semaphore.wait()
    }
}

AsyncRunner.run()
print("Program complete")
fflush(stdout)