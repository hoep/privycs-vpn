package com.privycs.vpn.update

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class UpdateManifestTest {
    /** Made by the Go code that signs the real manifest, with a test key. */
    private val key = "ea4a6c63e29c520abef5507b132ec5f9954776aebebe7b92421eea691446d22c"
    private val raw = """{"payload":"eyJzY2hlbWEiOjEsImlzc3VlZF9hdCI6IjIwMjctMDEtMDFUMDA6MDA6MDBaIiwicGxhdGZvcm1zIjp7ImFuZHJvaWQiOnsidmVyc2lvbiI6IjEuMS43LjEwIiwidXJsIjoiaHR0cHM6Ly9wbGF5Lmdvb2dsZS5jb20vc3RvcmUvYXBwcy9kZXRhaWxzP2lkPXgifSwiaW9zIjp7InZlcnNpb24iOiIxLjEuNy4xMCIsInVybCI6Imh0dHBzOi8vYXBwcy5hcHBsZS5jb20vYXBwL2lkMSJ9LCJtYWNvcy1zdG9yZSI6eyJ2ZXJzaW9uIjoiMS4xLjcuMTAiLCJ1cmwiOiJodHRwczovL2V4YW1wbGUuY29tL290aGVyIn19fQ==","signature":"P0bKCCYr354OLzLYOIwm8D0uvCKgO1te6TjzcLwzxmO8tv/pWP+R2mC4TMvZgrYKJ6p/p/CnbU6A6eVEiUijBg=="}"""

    @Test
    fun `a newer version is offered, an older one never`() {
        val manifest = UpdateManifest.parse(raw, key)
        assertNotNull(manifest)
        assertEquals("1.1.7.10", manifest!!.newer("1.1.7.9")?.version)
        for (current in listOf("1.1.7.10", "1.1.8", "2.0", "dev", "")) assertNull(current, manifest.newer(current))
    }

    @Test
    fun `only our signature counts`() {
        assertNull(UpdateManifest.parse(raw))
        assertNull(UpdateManifest.parse("<!doctype html>", key))
        assertNull(UpdateManifest.parse(raw.replace("eyJzY2hlbWEiOjEs", "eyJzY2hlbWEiOjIs"), key))
    }
}
