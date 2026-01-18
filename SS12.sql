CREATE DATABASE if not exists SS12;
USE SS12;
-- 1. Bảng customers (Khách hàng)
CREATE TABLE customers (
    customer_id INT PRIMARY KEY AUTO_INCREMENT,
    name VARCHAR(255) NOT NULL,
    email VARCHAR(255) UNIQUE NOT NULL,
    phone VARCHAR(20),
    address TEXT,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- 2. Bảng orders (Đơn hàng)
CREATE TABLE orders (
    order_id INT PRIMARY KEY AUTO_INCREMENT,
    customer_id INT NOT NULL,
    order_date TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    total_amount DECIMAL(10,2) DEFAULT 0,
    status ENUM('Pending', 'Completed', 'Cancelled') DEFAULT 'Pending',
    FOREIGN KEY (customer_id) REFERENCES customers(customer_id) ON DELETE CASCADE
);

-- 3. Bảng products (Sản phẩm)
CREATE TABLE products (
    product_id INT PRIMARY KEY AUTO_INCREMENT,
    name VARCHAR(255) NOT NULL,
    price DECIMAL(10,2) NOT NULL,
    description TEXT,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- 4. Bảng order_items (Chi tiết đơn hàng)
CREATE TABLE order_items (
    order_item_id INT PRIMARY KEY AUTO_INCREMENT,
    order_id INT NOT NULL,
    product_id INT NOT NULL,
    quantity INT NOT NULL CHECK (quantity > 0),
    price DECIMAL(10,2) NOT NULL,
    FOREIGN KEY (order_id) REFERENCES orders(order_id) ON DELETE CASCADE,
    FOREIGN KEY (product_id) REFERENCES products(product_id)
);

-- 5. Bảng inventory (Kho hàng)
CREATE TABLE inventory (
    product_id INT PRIMARY KEY,
    stock_quantity INT NOT NULL CHECK (stock_quantity >= 0),
    last_updated TIMESTAMP DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    FOREIGN KEY (product_id) REFERENCES products(product_id) ON DELETE CASCADE
);

-- 6. Bảng payments (Thanh toán)
CREATE TABLE payments (
    payment_id INT PRIMARY KEY AUTO_INCREMENT,
    order_id INT NOT NULL,
    payment_date TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    amount DECIMAL(10,2) NOT NULL,
    payment_method ENUM('Credit Card', 'PayPal', 'Bank Transfer', 'Cash') NOT NULL,
    status ENUM('Pending', 'Completed', 'Failed') DEFAULT 'Pending',
    FOREIGN KEY (order_id) REFERENCES orders(order_id) ON DELETE CASCADE
);

DELIMITER //
CREATE TRIGGER trg_check_stock_before_insert
BEFORE INSERT ON order_items
FOR EACH ROW
BEGIN
    DECLARE stock INT;
    SELECT stock_quantity INTO stock FROM inventory WHERE product_id = NEW.product_id;
    IF stock < NEW.quantity THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Lỗi: Số lượng tồn kho không đủ!';
    END IF;
END //
DELIMITER ;

DELIMITER //
CREATE TRIGGER trg_update_total_after_insert
AFTER INSERT ON order_items
FOR EACH ROW
BEGIN
    UPDATE orders 
    SET total_amount = total_amount + (NEW.quantity * NEW.price)
    WHERE order_id = NEW.order_id;
    
    -- Cập nhật trừ kho luôn cho đồng bộ
    UPDATE inventory 
    SET stock_quantity = stock_quantity - NEW.quantity
    WHERE product_id = NEW.product_id;
END //
DELIMITER ;

DELIMITER //
CREATE TRIGGER trg_check_stock_before_update
BEFORE UPDATE ON order_items
FOR EACH ROW
BEGIN
    DECLARE stock INT;
    SELECT stock_quantity INTO stock FROM inventory WHERE product_id = NEW.product_id;
    -- Cộng lại số lượng cũ vào kho tạm thời để kiểm tra khả năng đáp ứng số lượng mới
    IF (stock + OLD.quantity) < NEW.quantity THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Lỗi: Không đủ hàng trong kho để cập nhật!';
    END IF;
END //
DELIMITER ;

DELIMITER //
CREATE TRIGGER trg_update_total_after_update
AFTER UPDATE ON order_items
FOR EACH ROW
BEGIN
    -- Cập nhật lại tổng tiền đơn hàng
    UPDATE orders 
    SET total_amount = total_amount - (OLD.quantity * OLD.price) + (NEW.quantity * NEW.price)
    WHERE order_id = NEW.order_id;
    
    -- Cập nhật lại kho hàng
    UPDATE inventory 
    SET stock_quantity = stock_quantity + OLD.quantity - NEW.quantity
    WHERE product_id = NEW.product_id;
END //
DELIMITER ;

DELIMITER //
CREATE TRIGGER trg_prevent_delete_completed_order
BEFORE DELETE ON orders
FOR EACH ROW
BEGIN
    IF OLD.status = 'Completed' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Không thể xóa đơn hàng đã hoàn thành!';
    END IF;
END //
DELIMITER ;


DELIMITER //
CREATE PROCEDURE sp_create_order(
    IN p_customer_id INT,
    IN p_product_id INT,
    IN p_quantity INT,
    IN p_price DECIMAL(10,2)
)
BEGIN
    DECLARE v_stock INT;
    DECLARE v_order_id INT;

    -- Bắt đầu giao dịch
    START TRANSACTION;

    -- 1. Kiểm tra tồn kho
    SELECT stock_quantity INTO v_stock FROM inventory WHERE product_id = p_product_id FOR UPDATE;

    IF v_stock IS NULL OR v_stock < p_quantity THEN
        ROLLBACK;
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Lỗi: Sản phẩm không tồn tại hoặc không đủ hàng!';
    ELSE
        -- 2. Tạo đơn hàng mới
        INSERT INTO orders (customer_id, total_amount, status) 
        VALUES (p_customer_id, (p_quantity * p_price), 'Pending');
        
        SET v_order_id = LAST_INSERT_ID();

        -- 3. Thêm chi tiết đơn hàng
        INSERT INTO order_items (order_id, product_id, quantity, price)
        VALUES (v_order_id, p_product_id, p_quantity, p_price);

        -- 4. Trừ kho
        UPDATE inventory 
        SET stock_quantity = stock_quantity - p_quantity
        WHERE product_id = p_product_id;

        COMMIT;
    END IF;
END //
DELIMITER ;

DELIMITER //
CREATE PROCEDURE sp_pay_order(
    IN p_order_id INT,
    IN p_payment_method ENUM('Credit Card', 'PayPal', 'Bank Transfer', 'Cash')
)
BEGIN
    DECLARE v_status ENUM('Pending', 'Completed', 'Cancelled');
    DECLARE v_amount DECIMAL(10,2);

    START TRANSACTION;

    -- Kiểm tra trạng thái và lấy tổng tiền
    SELECT status, total_amount INTO v_status, v_amount FROM orders WHERE order_id = p_order_id FOR UPDATE;

    IF v_status != 'Pending' THEN
        ROLLBACK;
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Lỗi: Đơn hàng không ở trạng thái chờ thanh toán!';
    ELSE
        -- 1. Ghi nhận thanh toán
        INSERT INTO payments (order_id, amount, payment_method, status)
        VALUES (p_order_id, v_amount, p_payment_method, 'Completed');

        -- 2. Cập nhật trạng thái đơn hàng
        UPDATE orders SET status = 'Completed' WHERE order_id = p_order_id;

        COMMIT;
    END IF;
END //
DELIMITER ;

DELIMITER //
CREATE PROCEDURE sp_cancel_order(
    IN p_order_id INT
)
BEGIN
    DECLARE v_status ENUM('Pending', 'Completed', 'Cancelled');

    START TRANSACTION;

    SELECT status INTO v_status FROM orders WHERE order_id = p_order_id FOR UPDATE;

    IF v_status != 'Pending' THEN
        ROLLBACK;
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Lỗi: Chỉ có thể hủy đơn hàng đang chờ (Pending)!';
    ELSE
        -- 1. Hoàn trả kho (Dùng vòng lặp nếu có nhiều item, ở đây xử lý theo cấu trúc bài tập)
        UPDATE inventory i
        JOIN order_items oi ON i.product_id = oi.product_id
        SET i.stock_quantity = i.stock_quantity + oi.quantity
        WHERE oi.order_id = p_order_id;

        -- 2. Xóa chi tiết đơn hàng
        DELETE FROM order_items WHERE order_id = p_order_id;

        -- 3. Cập nhật trạng thái
        UPDATE orders SET status = 'Cancelled', total_amount = 0 WHERE order_id = p_order_id;

        COMMIT;
    END IF;
END //
DELIMITER ;

DROP PROCEDURE IF EXISTS sp_create_order;
DROP PROCEDURE IF EXISTS sp_pay_order;
DROP PROCEDURE IF EXISTS sp_cancel_order;

CREATE TABLE order_logs (

    log_id INT PRIMARY KEY AUTO_INCREMENT,

    order_id INT NOT NULL,

    old_status ENUM('Pending', 'Completed', 'Cancelled'),

    new_status ENUM('Pending', 'Completed', 'Cancelled'),

    log_date TIMESTAMP DEFAULT CURRENT_TIMESTAMP,

    FOREIGN KEY (order_id) REFERENCES orders(order_id) ON DELETE CASCADE

);


