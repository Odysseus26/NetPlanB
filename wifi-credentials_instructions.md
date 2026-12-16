# wifi-credentials
# Format: SSID|PASSWORD|DHCP4|ADDRESS|GATEWAY|DNS
#
#   SSID      : Wi-Fi network name (spaces allowed, no | characters)
#   PASSWORD  : WPA2/WPA3 passphrase (no quotes — write it bare)
#   DHCP4     : true  → ADDRESS, GATEWAY, DNS are ignored (leave empty)
#               false → ADDRESS and GATEWAY required, DNS optional
#   ADDRESS   : CIDR notation, e.g. 192.168.1.50/24
#   GATEWAY   : router IP, e.g. 192.168.1.1
#   DNS       : comma-separated, no spaces, e.g. 1.1.1.1,8.8.8.8
#
# Lines starting with # are comments. Blank lines are ignored.
# A literal | inside an SSID or password is not supported.
#
# IMPORTANT: this file must be owned by root (or the user who runs
# the script) and have mode 600:  chmod 600 wifi-credentials

# --- DHCP networks (simplest) ---
Home Private|mysecretpassword|true|||
HomeWifi|anotherpassword|true|||
CoffeeShop-Guest|guestpass|true|||

# --- Static IP networks ---
# Office network, fixed address
Office|corporatepass|false|10.0.0.42/24|10.0.0.1|10.0.0.1,8.8.8.8

# Static with only one DNS server
Lab|labpassword|false|192.168.1.50/24|192.168.1.1|1.1.1.1