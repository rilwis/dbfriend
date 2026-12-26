-- Test data for a THROWAWAY MySQL server: it adds accounts with known passwords.
create user if not exists 'native'@'%' identified with mysql_native_password by 'natpw'; grant all on *.* to 'native'@'%';
create user if not exists 'sha2'@'%' identified with caching_sha2_password by 'sha2pw'; grant all on *.* to 'sha2'@'%';
drop database if exists dbf_shop;
drop database if exists dbf_tmp;
create database dbf_shop character set utf8mb4; use dbf_shop;
create table customers(id int unsigned auto_increment primary key, name varchar(100) not null, email varchar(190) unique, note text null, created_at datetime default current_timestamp);
insert into customers(name,email,note) values ('Nguyễn Văn A','a@example.com',null),('<script>alert(1)</script>','b@example.com','it''s "quoted" \\ back'),('Chị C 😀','c@example.com','');
insert into customers(name,email) select concat('User ',n), concat('u',n,'@example.com') from (select a.i*10+b.i n from (select 0 i union select 1 union select 2 union select 3 union select 4 union select 5 union select 6 union select 7 union select 8 union select 9) a, (select 0 i union select 1 union select 2 union select 3 union select 4 union select 5 union select 6 union select 7 union select 8 union select 9) b) t;
create table orders(id bigint primary key auto_increment, customer_id int unsigned not null, total decimal(10,2), status enum('new','paid') default 'new', payload blob, key(customer_id), constraint fk_c foreign key(customer_id) references customers(id));
insert into orders(customer_id,total,status,payload) values (1,10.50,'paid',x'00ff10'),(2,99.99,'new',null);
create table `we``ird tbl`(a int, b varchar(10)); insert into `we``ird tbl` values (1,'x'),(1,'x'),(null,'y');
create view v_paid as select * from orders where status='paid';
