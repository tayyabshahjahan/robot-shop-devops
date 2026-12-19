package com.instana.robotshop.shipping;

import org.springframework.data.repository.CrudRepository;
import org.springframework.data.repository.PagingAndSortingRepository;

public interface CodeRepository extends CrudRepository<Code, Long>, PagingAndSortingRepository<Code, Long> {

    Iterable<Code> findAll();

    Code findById(long id);
}
