package org.mifos.lite;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

import org.junit.jupiter.api.Test;

class LiteDbTest {

    @Test
    void validNames() {
        assertEquals("gorilla", LiteDb.validName("gorilla"));
        assertEquals("lite_tenants", LiteDb.validName("lite_tenants"));
    }

    @Test
    void invalidNames() {
        for (String bad : new String[] {"Gorilla", "x;drop database y", "", "a".repeat(64)}) {
            assertThrows(IllegalArgumentException.class, () -> LiteDb.validName(bad), bad);
        }
    }

    @Test
    void sql() {
        assertEquals("CREATE DATABASE \"gorilla\"", LiteDb.createSql("gorilla"));
        assertEquals("DROP DATABASE IF EXISTS \"gorilla\" WITH (FORCE)", LiteDb.dropSql("gorilla"));
    }
}
