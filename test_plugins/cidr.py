"""외부 컬렉션(netaddr) 없이 쓰는 CIDR 검사."""
import ipaddress


def in_any_cidr(ip, cidrs):
    addr = ipaddress.ip_address(ip)
    return any(addr in ipaddress.ip_network(c, strict=False) for c in cidrs)


class TestModule:
    def tests(self):
        return {"in_any_cidr": in_any_cidr}
