FROM mariadb:11.8.8
COPY start.sh /usr/local/bin/start-frappe-mariadb
RUN chmod 755 /usr/local/bin/start-frappe-mariadb
ENTRYPOINT ["/usr/local/bin/start-frappe-mariadb"]
