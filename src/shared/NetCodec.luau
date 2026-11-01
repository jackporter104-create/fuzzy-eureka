--!strict
--[[
	NetCodec
	========
	Binary encoding for the high-frequency economy snapshot.

	Snapshot layout (40 bytes, little-endian):
	    f64 rp.m | f64 rp.e | f64 rate.m | f64 rate.e | f64 serverTime

	Why a buffer: a fixed 40-byte payload is cheaper to replicate than a nested table with string
	keys, and well under the UnreliableRemoteEvent payload limit. Doubles round-trip bit-exactly.
	The client re-validates on decode — server bugs shouldn't be able to crash the UI with NaN.
]]

local BigNumber = require("./BigNumber")
type BigNumber = BigNumber.BigNumber

local NetCodec = {}

NetCodec.SNAPSHOT_SIZE = 40

function NetCodec.encodeSnapshot(rp: BigNumber, rate: BigNumber, serverTime: number): buffer
	local b = buffer.create(NetCodec.SNAPSHOT_SIZE)
	buffer.writef64(b, 0, rp.m)
	buffer.writef64(b, 8, rp.e)
	buffer.writef64(b, 16, rate.m)
	buffer.writef64(b, 24, rate.e)
	buffer.writef64(b, 32, serverTime)
	return b
end

function NetCodec.decodeSnapshot(b: any): (BigNumber?, BigNumber?, number?)
	if type(b) ~= "buffer" or buffer.len(b) ~= NetCodec.SNAPSHOT_SIZE then
		return nil, nil, nil
	end
	local rp = BigNumber.deserialize({ m = buffer.readf64(b, 0), e = buffer.readf64(b, 8) })
	local rate = BigNumber.deserialize({ m = buffer.readf64(b, 16), e = buffer.readf64(b, 24) })
	local t = buffer.readf64(b, 32)
	if rp == nil or rate == nil or not BigNumber.isFiniteNumber(t) then
		return nil, nil, nil
	end
	return rp, rate, t
end

return table.freeze(NetCodec)
