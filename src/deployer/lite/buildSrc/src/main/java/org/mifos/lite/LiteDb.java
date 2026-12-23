package org.mifos.lite;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.List;

final class LiteDb {

    private LiteDb() {}

    /** Names reach SQL only through here: DDL cannot take bind parameters. */
    static String validName(String name) {
        if (name == null || !name.matches("^[a-z][a-z0-9_]{0,62}$")) {
            throw new IllegalArgumentException("invalid database name: " + name);
        }
        return name;
    }

    static String createSql(String name) {
        return "CREATE DATABASE \"" + validName(name) + "\"";
    }

    static String dropSql(String name) {
        return "DROP DATABASE IF EXISTS \"" + validName(name) + "\" WITH (FORCE)";
    }

    /** Creates the missing databases and returns them. */
    static List<String> create(Connection admin, List<String> names) throws SQLException {
        List<String> created = new ArrayList<>();
        for (String name : names) {
            String sql = createSql(name); // validates before any query
            try (PreparedStatement q = admin.prepareStatement("SELECT 1 FROM pg_database WHERE datname = ?")) {
                q.setString(1, name);
                try (ResultSet rs = q.executeQuery()) {
                    if (rs.next()) {
                        continue;
                    }
                }
            }
            try (Statement s = admin.createStatement()) {
                s.execute(sql);
            }
            created.add(name);
        }
        return created;
    }

    static void drop(Connection admin, List<String> names) throws SQLException {
        for (String name : names) {
            try (Statement s = admin.createStatement()) {
                s.execute(dropSql(name));
            }
        }
    }
}
